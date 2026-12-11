import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// 4 Dec: only working sessions on the map, and pings both ways between an owner and its agents.
final class MapLiveTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func session(_ id: String, _ state: LiveSession.State, busy: Bool? = nil, ended ago: TimeInterval? = nil) -> LiveSession {
        var row = LiveSession(id: id, title: "Sample", startedAt: now.addingTimeInterval(-900), lastActivityAt: now.addingTimeInterval(-(ago ?? 0)))
        row.state = state; row.isRunning = true; row.live = true; row.processBusy = busy
        if let ago {
            row.lastTurnEndedAt = now.addingTimeInterval(-ago)
            var evidence = SessionRecoveryEvidence(); evidence.turnEnded = true; row.recoveryEvidence = evidence
        }
        return row
    }
    private func shown(_ rows: [LiveSession], flow: RoutingFlowSnapshot = .init()) -> Set<String> {
        Set(LiveMapGraph.rows(flow: flow, live: LiveSessionsSnapshot(sessions: rows), missions: .init(), at: now).map(\.id))
    }
    func testFinishedTurnsStayWhileAgentsRowsAreLive() {
        for ago in [0.0, 1, 30, 299] {
            XCTAssertEqual(shown([session("local_a", .idle, ended: ago)]), ["local_a"], "no word from the process, \(ago) s")
            XCTAssertEqual(shown([session("local_a", .idle, busy: false, ended: ago)]), ["local_a"], "process says idle, \(ago) s")
            XCTAssertEqual(shown([session("local_a", .ended, ended: ago)]), ["local_a"], "ended \(ago) s")
        }
    }
    func testWorkingSessionsNeverLeave() {
        for busy in [nil, true] as [Bool?] {
            var tool = session("local_a", .tool, busy: busy); tool.lastActivityAt = now.addingTimeInterval(-3600)
            XCTAssertEqual(shown([tool]), ["local_a"], "a long silent tool call")
            XCTAssertEqual(shown([session("local_a", .thinking, busy: busy)]), ["local_a"])
        }
        var command = session("local_a", .idle, busy: false, ended: 600); command.runsCommand = true
        XCTAssertEqual(shown([command]), ["local_a"], "a command still running after its turn")
        var job = session("local_a", .idle, ended: 600); job.recoveryEvidence?.backgroundJobs = ["job"]
        XCTAssertEqual(shown([job]), ["local_a"], "a live background job")
    }
    func testOrchestratorSessionStaysWhileItsAgentsRowIsLive() {
        func seat(_ row: LiveSession) -> Set<String> { var row = row; row.recoverySeat = "orchestrator"; return shown([row]) }
        XCTAssertEqual(seat(session("local_seat", .idle, ended: 5)), ["local_seat"])
        XCTAssertEqual(seat(session("local_seat", .idle, busy: false, ended: 5)), ["local_seat"])
        XCTAssertEqual(seat(session("local_seat", .tool)), ["local_seat"])
        XCTAssertEqual(seat(session("local_seat", .idle, busy: true)), ["local_seat"])
    }
    func testAParentStaysForAWorkingAgentAndSaysSo() {
        var parent = session("local_a", .idle, busy: false, ended: 600), child = session("local_a/agent-1", .tool)
        child.parentId = "local_a"; child.isRunning = false
        XCTAssertEqual(shown([parent, child]), ["local_a", "local_a/agent-1"])
        parent.waitingOn = LiveSession.waitingOn(parent, agents: 1)
        XCTAssertEqual(parent.waitingOn, "Waiting on 1 agent")
        XCTAssertEqual(parent.activity(now: now), .working, "Never Idle while its agent works")
        child.state = .ended
        XCTAssertEqual(shown([parent, child]), ["local_a", "local_a/agent-1"])
        child.state = .idle
        XCTAssertEqual(shown([parent, child]), ["local_a", "local_a/agent-1"], "a quiet agent holds nothing up")
    }

    // MARK: Words

    /// 4 Dec: a scheduled session working by its process's own word was labelled "Idle", the last record's word.
    func testAWorkingRowNeverShowsARestingWord() {
        for status in ["Idle", "Ready", "Done", "Stopped", "Running", "completed", "idle", "Waiting on you"] {
            for busy in [true, false] {
                var row = session("local_a", .idle, busy: busy); row.status = status; if !busy { row.runsCommand = true }
                XCTAssertEqual(shown([row]), ["local_a"])
                XCTAssertEqual(LiveSession.workingWords(row, now: now), row.displayTitle, status)
            }
        }
        var plain = session("local_a", .idle, busy: true); plain.status = "Editing the sample notes"
        XCTAssertEqual(LiveSession.workingWords(plain, now: now), "Editing the sample notes")
        var asking = session("local_a", .waiting_on_user); asking.status = "Waiting on you"
        XCTAssertNil(LiveSession.workingWords(asking, now: now), "a real wait keeps its own words")
        XCTAssertNil(LiveSession.workingWords(session("local_a", .idle, busy: false), now: now))
    }
    func testHarnessLinesAreNeverAStatus() {
        for line in ["Delegation triage: in-session, one lane.", "Delegation triage: fan-out — 3 chunks.", "Re-triage: scope grew.", "[intelligent-delegation] active",
                     "<system-reminder>", "CAVEMAN MODE ACTIVE", "[session title check] fine"] {
            XCTAssertEqual(UserFacingText.task(line), "", line)
            XCTAssertEqual(SessionStatusSentence.make(tool: nil, assistant: line), "Thinking", line)
            XCTAssertEqual(UserFacingText.task(line + "\nCheck the sample build"), "Check the sample build", line)
        }
        for plain in ["Triage the open issues", "Delegate the review", "Session title rules: rewrite them"] { XCTAssertEqual(UserFacingText.task(plain), plain) }
    }

    // MARK: Pings

    private func geometry(_ pairs: [(String, String)]) -> MapGeometry {
        var map = MapGeometry()
        for (index, pair) in pairs.enumerated() {
            let from = CGPoint(x: 200, y: 200), at = CGPoint(x: 40 + index * 60, y: 320), path = CGMutablePath()
            path.move(to: from); path.addLine(to: at)
            map.nodes.append(.init(id: pair.1, parent: pair.0, kind: .agent, centre: at, radius: 14, frame: CGRect(x: at.x - 20, y: at.y - 20, width: 40, height: 40)))
            map.edges.append(.init(id: MapGeometry.edgeID(pair.0, pair.1), from: pair.0, to: pair.1, path: path))
        }
        return map
    }
    private func agent(_ id: String, _ owner: String) -> LiveSession {
        var row = session(id, .tool); row.parentId = owner; row.startedAt = now.addingTimeInterval(-600); return row
    }
    private func at(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }
    func testMessagesGoDownAndHandBacksComeUpOnceEach() {
        for (owner, drawnFrom) in [("local_seat", MapGeometry.pulsarID), ("local_job", "local_job")] {
            let id = owner + "/agent-a1", map = geometry([(drawnFrom, id)]), edge = MapGeometry.edgeID(drawnFrom, id)
            var events = MapEvents(), row = agent(id, owner), parent = session(owner, .tool)
            func read(_ seconds: TimeInterval) -> [MapEvent] {
                events.reduce(rows: [parent, row], hops: [], geometry: map, seats: ["local_seat"], now: at(seconds))
            }
            row.briefedAt = at(-5); row.handedBackAt = at(-3)
            XCTAssertEqual(read(0), [], "history is not replayed")
            row.briefedAt = at(1)
            XCTAssertEqual(read(2).map { [$0.edge, "\($0.kind)"] }, [[edge, "brief"]])
            XCTAssertEqual(read(3), [])
            row.handedBackAt = at(4)
            XCTAssertEqual(read(5).map { [$0.edge, "\($0.kind)"] }, [[edge, "result"]], "interim")
            XCTAssertEqual(read(6), [])
            row.handedBackAt = at(20)
            XCTAssertEqual(read(21).map(\.kind), [.result], "a second hand-back soon after is another one")
            parent.title = "Changed"
            XCTAssertEqual(read(30), [])
            row.handedBackAt = at(31)
            XCTAssertEqual(read(200), [], "late evidence is history")
        }
    }
    func testOneHandBackRecordedTwiceIsDrawnOnce() {
        for noticeFirst in [false, true] {
            let id = "local_seat/agent-a1", map = geometry([(MapGeometry.pulsarID, id)])
            var events = MapEvents(), row = agent(id, "local_seat")
            let parent = session("local_seat", .tool)
            func read(_ seconds: TimeInterval) -> [MapEvent.Kind] {
                events.reduce(rows: [parent, row], hops: [], geometry: map, seats: ["local_seat"], now: at(seconds)).map(\.kind)
            }
            _ = read(0)
            func end() { row.state = .ended; row.status = "Done" }
            if noticeFirst { row.handedBackAt = at(1) } else { end() }
            var kinds = read(2)
            if noticeFirst { end() } else { row.handedBackAt = at(3) }
            kinds += read(4)
            XCTAssertEqual(kinds.filter { $0 == .result }.count, 1, "notice first: \(noticeFirst)")
            XCTAssertEqual(kinds.filter { $0 == .finished }.count, 1)
        }
    }

    /// The real path: an owner's transcript as Claude Code writes it.
    func testTheOwnersTranscriptMarksItsAgentsRow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let owner = UUID().uuidString.lowercased(), agentID = "a27454b1c0d1e2f30"
        let project = root.appendingPathComponent(".claude/projects/fixture"), file = project.appendingPathComponent(owner + ".jsonl")
        let child = project.appendingPathComponent(owner + "/subagents/agent-\(agentID).jsonl")
        try FileManager.default.createDirectory(at: child.deletingLastPathComponent(), withIntermediateDirectories: true)
        var clock = Date().addingTimeInterval(-20)
        func stamp() -> String { clock.addTimeInterval(1); return ISO8601DateFormatter().string(from: clock) }
        func append(_ url: URL, _ object: [String: Any]) throws {
            var line = try JSONSerialization.data(withJSONObject: object.merging(["timestamp": stamp(), "uuid": UUID().uuidString]) { old, _ in old }); line.append(10)
            if let handle = try? FileHandle(forWritingTo: url) { try handle.seekToEnd(); try handle.write(contentsOf: line); try handle.close() } else { try line.write(to: url) }
        }
        try append(file, ["type": "user", "message": ["role": "user", "content": "Start the sample work"]])
        try append(file, ["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "id": "t0", "name": "Agent", "input": ["description": "Sample"]]]]])
        try append(file, ["type": "user", "toolUseResult": ["agentId": agentID, "status": "async_launched"], "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t0", "content": "launched"]]]])
        try append(child, ["type": "user", "isSidechain": true, "agentId": agentID, "message": ["role": "user", "content": "Pull the sample figures"]])
        try append(child, ["type": "assistant", "isSidechain": true, "agentId": agentID, "message": ["role": "assistant", "content": [["type": "tool_use", "id": "c1", "name": "Bash", "input": ["command": "true"]]]]])
        let engine = LiveSessions(home: root, processProvider: { [] })
        func row() async throws -> LiveSession { await engine.refresh(); let all = await engine.snapshot().sessions; return try XCTUnwrap(all.first { $0.id.hasSuffix("/agent-" + agentID) }, "\(all.map(\.id))") }
        var got = try await row()
        XCTAssertNil(got.briefedAt); XCTAssertNil(got.handedBackAt)
        func send(_ tool: String, _ reply: String, error: Bool = false) throws {
            try append(file, ["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "id": tool, "name": "SendMessage", "input": ["to": agentID, "message": "SECRETBODY"]]]]])
            try append(file, ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": tool, "is_error": error, "content": [["type": "text", "text": reply]]]]]])
        }
        try send("s1", #"{"success":false,"message":"Agent not found"}"#)
        try send("s2", "boom", error: true)
        got = try await row(); XCTAssertNil(got.briefedAt, "a refused send is not a message")
        try send("s3", #"{"success":true,"message":"Message queued for delivery to a27454b at its next tool round."}"#)
        got = try await row(); let first = try XCTUnwrap(got.briefedAt)
        try send("s4", #"{"success":true,"message":"Resuming agent a27454b","resumedAgentId":"a27454b1c0d1e2f30"}"#)
        got = try await row(); XCTAssertGreaterThan(try XCTUnwrap(got.briefedAt), first, "waking a stopped agent reaches it too")
        func notice(_ task: String, _ status: String, _ summary: String, queued: Bool) throws {
            let text = "<task-notification>\n<task-id>\(task)</task-id>\n<status>\(status)</status>\n<summary>\(summary)</summary>\n<result>SECRETBODY \(clock)</result>\n</task-notification>"
            if queued {
                try append(file, ["type": "queue-operation", "operation": "enqueue", "sessionId": owner, "content": text])
                try append(file, ["type": "queue-operation", "operation": "dequeue", "sessionId": owner])
            }
            try append(file, ["type": "user", "origin": ["kind": "task-notification"], "message": ["role": "user", "content": text]])
        }
        try notice("bc2000000", "completed", "Background command \"Sample\" completed (exit code 0)", queued: true)
        try notice(agentID, "killed", "Agent \"Sample\" was stopped by Claude", queued: true)
        got = try await row(); XCTAssertNil(got.handedBackAt, "a command or a stopped agent hands nothing back")
        try notice(agentID, "completed", "Agent \"Sample\" is waiting on its own background work", queued: true)
        got = try await row(); let interim = try XCTUnwrap(got.handedBackAt)
        clock.addTimeInterval(2)
        try notice(agentID, "completed", "Agent \"Sample\" finished", queued: false)
        got = try await row(); XCTAssertGreaterThan(try XCTUnwrap(got.handedBackAt), interim)
        let stored = String(decoding: try JSONEncoder().encode(got), as: UTF8.self)
        XCTAssertFalse(stored.contains("SECRETBODY"), "no message text is kept")
        await engine.stop()
    }

    /// A message reaches an agent as a meta record in its own transcript, whoever sent it; the
    /// sender's record of the same message seconds later is not a second message. A child writing
    /// to its lead by id reports up.
    func testEveryMessageBetweenAgentsMarksOneMomentInTheRightDirection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let owner = UUID().uuidString.lowercased(), lead = "a1eadbeef00000001", kid = "a0kidbeef00000002"
        let project = root.appendingPathComponent(".claude/projects/fixture"), file = project.appendingPathComponent(owner + ".jsonl")
        let agents = project.appendingPathComponent(owner + "/subagents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let leadFile = agents.appendingPathComponent("agent-\(lead).jsonl"), kidFile = agents.appendingPathComponent("agent-\(kid).jsonl")
        try JSONSerialization.data(withJSONObject: ["description": "Nova: lead"]).write(to: agents.appendingPathComponent("agent-\(lead).meta.json"))
        try JSONSerialization.data(withJSONObject: ["description": "Sentinel: kid", "parentAgentId": lead]).write(to: agents.appendingPathComponent("agent-\(kid).meta.json"))
        var clock = Date().addingTimeInterval(-20)
        func append(_ url: URL, _ object: [String: Any], step: TimeInterval = 1) throws {
            clock.addTimeInterval(step)
            var line = try JSONSerialization.data(withJSONObject: object.merging(["timestamp": ISO8601DateFormatter().string(from: clock), "uuid": UUID().uuidString]) { old, _ in old }); line.append(10)
            if let handle = try? FileHandle(forWritingTo: url) { try handle.seekToEnd(); try handle.write(contentsOf: line); try handle.close() } else { try line.write(to: url) }
        }
        try append(file, ["type": "user", "message": ["role": "user", "content": "Start"]])
        for (url, id) in [(leadFile, lead), (kidFile, kid)] {
            try append(url, ["type": "user", "isSidechain": true, "agentId": id, "message": ["role": "user", "content": "Work"]])
            try append(url, ["type": "assistant", "isSidechain": true, "agentId": id, "message": ["role": "assistant", "content": [["type": "tool_use", "id": "b-" + id, "name": "Bash", "input": ["command": "true"]]]]])
        }
        let engine = LiveSessions(home: root, processProvider: { [] })
        func row(_ id: String) async throws -> LiveSession { await engine.refresh(); let all = await engine.snapshot().sessions; return try XCTUnwrap(all.first { $0.id.hasSuffix("/agent-" + id) }) }
        // The coordinator writes to the lead: the lead's own transcript records it arriving...
        try append(leadFile, ["type": "user", "isMeta": true, "agentId": lead, "message": ["role": "user", "content": [["type": "text", "text": "The coordinator sent a message while you were working:\nSECRET"]]]])
        let leadFirst = try await row(lead)
        let briefed = try XCTUnwrap(leadFirst.briefedAt)
        // ...and the owner's record of sending it, two seconds later, is the same message.
        try append(file, ["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "id": "s1", "name": "SendMessage", "input": ["to": lead, "message": "SECRET"]]]]], step: 1)
        try append(file, ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "s1", "content": #"{"success":true,"message":"Message queued for delivery"}"#]]]], step: 1)
        let leadSecond = try await row(lead)
        XCTAssertEqual(leadSecond.briefedAt, briefed, "one message, one moment")
        // The kid writes to its lead by id: up the kid's line, never down the lead's.
        try append(kidFile, ["type": "assistant", "isSidechain": true, "agentId": kid, "message": ["role": "assistant", "content": [["type": "tool_use", "id": "k1", "name": "SendMessage", "input": ["to": lead, "message": "SECRET"]]]]], step: 15)
        try append(kidFile, ["type": "user", "isSidechain": true, "agentId": kid, "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "k1", "content": #"{"success":true,"message":"Message queued for delivery"}"#]]]])
        let kidRow = try await row(kid)
        XCTAssertNotNil(kidRow.handedBackAt)
        XCTAssertNil(kidRow.briefedAt)
        let leadThird = try await row(lead)
        XCTAssertEqual(leadThird.briefedAt, briefed, "the lead got no message down its own line")
        let stored = String(decoding: try JSONEncoder().encode(kidRow), as: UTF8.self)
        XCTAssertFalse(stored.contains("SECRET"))
        await engine.stop()
    }

    // MARK: Drawn

    @MainActor private final class Stage: ObservableObject {
        @Published var rows: [LiveSession] = []
        @Published var reading = MapReading()
        func read(_ rows: [LiveSession]) { self.rows = rows; reading = MapReading(rows: rows, hops: [], seats: ["seat"], visible: true, stamp: reading.stamp + 1) }
    }
    private struct Holder: View {
        @ObservedObject var stage: Stage
        let portraits: [String: Image], size: CGSize
        var body: some View {
            StackedMapView(rows: stage.rows, byID: Dictionary(uniqueKeysWithValues: stage.rows.map { ($0.id, $0) }), portraits: portraits, size: size, stale: false,
                           isSeat: { $0.id == "seat" }, ask: { _ in }, reading: stage.reading)
        }
    }
    /// From a row's new moment to a travelling pulse on the real map, down and up, for the
    /// Orchestrator's agent and a session's. PULSAR_PING_SHOTS=<folder> also saves the frames.
    @MainActor func testEachDirectionIsDrawnOnTheMap() async throws {
        _ = NSApplication.shared
        let size = CGSize(width: 760, height: 560), started = Date().addingTimeInterval(-600)
        func make(_ id: String, _ parent: String?, _ category: String, _ title: String) -> LiveSession {
            var row = LiveSession(id: id, title: title, startedAt: started, lastActivityAt: Date())
            row.parentId = parent; row.droneCategory = category; row.state = .tool; row.isRunning = true; row.live = true; return row
        }
        let base = [make("job", nil, "nova", "Sample build"), make("seat/agent-a1", "seat", "voyager", "Pull the sample figures"), make("job/agent-a2", "job", "sentinel", "Check the sample")]
        let portraits = Dictionary(uniqueKeysWithValues: DroneRegistry.drones.compactMap { drone in SharedFaceImageCache.shared.image(named: drone.portraitAsset).map { (drone.category, Image(nsImage: $0)) } })
        let stage = Stage()
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: size.width, height: size.height + 34), styleMask: [.borderless], backing: .buffered, defer: false)
        window.simulatedOcclusion = .visible; window.pinnedBackingScale = 2; window.appearance = NSAppearance(named: .darkAqua)
        let host = NSHostingView(rootView: Holder(stage: stage, portraits: portraits, size: size).background(DesignTokens.surface))
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func settle(_ ticks: Int) async throws { for _ in 0..<ticks { try await SafeSleep.sleep(.milliseconds(30)); host.layoutSubtreeIfNeeded() } }
        func surface(_ view: NSView) -> MapMotionSurface? { (view as? MapMotionSurface) ?? view.subviews.lazy.compactMap(surface).first }
        stage.read(base); try await settle(20)
        let motion = try XCTUnwrap(surface(host))
        XCTAssertEqual(motion.pulsesStarted, 0)
        XCTAssertEqual(motion.animationCount, 0, "nothing moves until something happens")
        var rows = base, count = 0
        for (name, index, down) in [("orchestrator-to-agent", 1, true), ("agent-to-orchestrator", 1, false), ("session-to-agent", 2, true), ("agent-to-session", 2, false)] {
            if down { rows[index].briefedAt = Date() } else { rows[index].handedBackAt = Date() }
            stage.read(rows); try await settle(6)
            count += 1
            XCTAssertEqual(motion.pulsesStarted, count, name)
            if let folder = ProcessInfo.processInfo.environment["PULSAR_PING_SHOTS"] {
                for frame in 0..<3 {
                    let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: image)
                    if let context = NSGraphicsContext(bitmapImageRep: image)?.cgContext, let root = motion.layer {
                        let box = motion.convert(motion.bounds, to: host)
                        // The bitmap's context already works in points.
                        context.translateBy(x: box.minX, y: host.isFlipped ? host.bounds.height - box.minY : box.maxY); context.scaleBy(x: 1, y: -1)
                        // Moving layers are transparent at rest: each is drawn where its running animation has it.
                        func draw(_ layer: CALayer) {
                            let live = layer.presentation() ?? layer
                            context.saveGState(); defer { context.restoreGState() }
                            if layer !== root {
                                context.translateBy(x: live.position.x, y: live.position.y)
                                context.concatenate(live.affineTransform())
                                context.translateBy(x: -live.bounds.width * live.anchorPoint.x - live.bounds.minX, y: -live.bounds.height * live.anchorPoint.y - live.bounds.minY)
                            }
                            guard live.opacity > 0.01 else { return }
                            context.setAlpha(CGFloat(live.opacity)); context.beginTransparencyLayer(auxiliaryInfo: nil)
                            if let shape = live as? CAShapeLayer, let path = shape.path {
                                if let fill = shape.fillColor { context.addPath(path); context.setFillColor(fill); context.fillPath() }
                                if let stroke = shape.strokeColor { context.addPath(path); context.setStrokeColor(stroke); context.setLineWidth(shape.lineWidth); context.strokePath() }
                            } else if let glow = live as? CAGradientLayer, let colours = glow.colors, let gradient = CGGradient(colorsSpace: nil, colors: colours as CFArray, locations: glow.locations?.map { CGFloat(truncating: $0) }) {
                                let centre = CGPoint(x: glow.bounds.midX, y: glow.bounds.midY)
                                context.drawRadialGradient(gradient, startCenter: centre, startRadius: 0, endCenter: centre, endRadius: glow.bounds.width / 2, options: [])
                            }
                            layer.sublayers?.forEach(draw)
                            context.endTransparencyLayer()
                        }
                        draw(root)
                    }
                    try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name)-\(frame).png"))
                    try await SafeSleep.sleep(.milliseconds(180))
                }
            }
            stage.read(rows); try await settle(50)
            XCTAssertEqual(motion.pulsesStarted, count, "once each: " + name)
        }
    }
}

/// 11 Dec 2026: grey is for an idle or dead agent only. Every state, and which one wins.
final class AgentMapStatusTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private typealias T = DesignTokens.MapStatus
    private func row(_ state: LiveSession.State, quiet: TimeInterval = 0) -> LiveSession {
        var row = LiveSession(id: "local_s", title: "Sample", startedAt: now.addingTimeInterval(-3600), lastActivityAt: now.addingTimeInterval(-quiet))
        row.state = state; row.isRunning = true; row.live = true
        return row
    }
    private func status(_ row: LiveSession, helpers: Int = 0, needsYou: Bool = false, blocked: Bool = false, speaking: Bool = false) -> AgentMapStatus {
        AgentMapStatus.of(row, helpers: helpers, needsYou: needsYou, blocked: blocked, speaking: speaking, now: now)
    }
    private func bash(_ command: String, quiet: TimeInterval) -> LiveSession {
        var r = row(.tool, quiet: quiet)
        r.tool = "Bash"; r.pendingToolCall = LiveSession.ToolCall(tool: "Bash", input: ["command": command])
        return r
    }

    func testBackgroundBuildQuietForTenMinutesIsRunningACommandNotGrey() {
        let r = bash("cd /work/app && CLANG_MODULE_CACHE_PATH=x bash scripts/build.sh --release", quiet: 600)
        let s = status(r)
        XCTAssertEqual(s, .runningCommand("build.sh", since: r.lastActivityAt))
        XCTAssertEqual(s.label(now: now), "build.sh · 10m")
        XCTAssertFalse(s.isGrey(now: now))
        XCTAssertTrue(s.isActive)
    }
    func testTestRunReadsAsRunningACommand() {
        let s = status(bash("swift test --build-system native --disable-sandbox", quiet: 180))
        XCTAssertEqual(s.kind, "running-command")
        XCTAssertEqual(s.label(now: now), "swift test · 3m")
        XCTAssertFalse(s.isGrey(now: now))
    }
    func testCommandProgressingAfterTheTurnIsRunningACommand() {
        var r = row(.waiting_on_user, quiet: 900); r.runsCommand = true; r.lastAction = "npm test"
        XCTAssertEqual(status(r).label(now: now), "npm test · 15m")
    }
    func testProgramNamesKeepNoArguments() {
        XCTAssertEqual(AgentMapStatus.program("python3 /a/b/check_fonts.py --token=abc"), "check_fonts.py")
        XCTAssertEqual(AgentMapStatus.program("TOKEN=secret gh pr view 12"), "gh pr")
        XCTAssertEqual(AgentMapStatus.program("curl -H 'Authorization: x' https://example.com/a"), "curl", "Only the program, never its arguments")
        XCTAssertNil(AgentMapStatus.program("./a-very-long-script-name-that-is-too-long.sh"))
        XCTAssertEqual(status(bash("curl https://example.com/a?b=c&d", quiet: 0)).kind, "running-command", "Unsafe words fall back to the tool name")
    }
    func testEveryState() {
        XCTAssertEqual(status(row(.thinking, quiet: 30)), .thinking, "written in the last 90 s")
        XCTAssertEqual(status(row(.thinking, quiet: 300)), .thinking, "mid-turn and not yet quiet long enough to stall")
        XCTAssertEqual(status(row(.idle, quiet: 30)), .thinking, "written in the last 90 s with no turn marker")
        var busy = row(.thinking, quiet: 3600); busy.processBusy = true
        XCTAssertEqual(status(busy), .thinking, "the process says it is mid-turn")
        XCTAssertEqual(status(row(.idle, quiet: 600), helpers: 3), .waitingOnHelpers(3))
        var monitor = row(.tool, quiet: 1200); monitor.tool = "Monitor"; monitor.pendingToolCall = .init(tool: "Monitor")
        XCTAssertEqual(status(monitor), .waitingOutside("monitor"))
        XCTAssertEqual(status(monitor).label(now: now), "waiting · monitor")
        XCTAssertEqual(status(bash("sleep 160", quiet: 60)), .waitingOutside("sleep"))
        var armed = row(.waiting_on_user, quiet: 1200); armed.recoveryEvidence = SessionRecoveryEvidence(toolNames: ["Monitor": "Monitor"])
        XCTAssertEqual(status(armed), .waitingOutside("monitor"), "a monitor left armed when the turn ended")
        XCTAssertEqual(status(row(.idle), speaking: true), .speaking)
        XCTAssertEqual(status(row(.idle, quiet: 600), needsYou: true), .needsYou)
        XCTAssertEqual(status(row(.idle, quiet: 600), blocked: true), .error)
        var stalled = row(.thinking, quiet: T.stalledAfter + 120); stalled.processBusy = false
        XCTAssertEqual(status(stalled), .stalled(since: stalled.lastActivityAt))
        XCTAssertEqual(status(stalled).label(now: now), "stalled · 12m")
        var done = row(.ended, quiet: 10); done.lastTurnEndedAt = now.addingTimeInterval(-10)
        XCTAssertEqual(status(done), .done(at: now.addingTimeInterval(-10)))
        XCTAssertFalse(status(done).isGrey(now: now), "done keeps its colour for a minute")
        XCTAssertTrue(status(done).isGrey(now: now.addingTimeInterval(T.doneDim)), "then greys")
        var stopped = row(.idle, quiet: 600); stopped.recoveryEvidence = SessionRecoveryEvidence(intentionallyStopped: true)
        XCTAssertEqual(status(stopped), .stopped)
        XCTAssertEqual(status(row(.idle, quiet: 600)), .idle)
        XCTAssertEqual(status(row(.waiting_on_user, quiet: 600)), .idle, "at its prompt with nothing running")
    }
    func testOnlyIdleStoppedAndLongDoneAreGrey() {
        let all: [AgentMapStatus] = [.needsYou, .error, .speaking, .runningCommand("x", since: now), .waitingOnHelpers(1), .waitingOutside(nil),
                                     .thinking, .stalled(since: now), .done(at: now), .stopped, .idle]
        XCTAssertEqual(all.map(\.rank), Array(0..<all.count), "listed in precedence order")
        XCTAssertEqual(all.filter { $0.isGrey(now: now) }, [.stopped, .idle])
    }
    func testPrecedence() {
        let base = AgentMapStatus.Signals(lastWrite: now.addingTimeInterval(-T.stalledAfter - 1))
        var s = base
        s.cancelled = true; XCTAssertEqual(AgentMapStatus.resolve(s, now: now), .stopped)
        s.endedAt = now; XCTAssertEqual(AgentMapStatus.resolve(s, now: now), .done(at: now), "done over stopped")
        s.turnOpen = true; XCTAssertEqual(AgentMapStatus.resolve(s, now: now).kind, "stalled", "stalled over done")
        s.processAlive = true; XCTAssertEqual(AgentMapStatus.resolve(s, now: now), .thinking, "thinking over stalled")
        s.outsideArmed = true; s.outside = "CI"; XCTAssertEqual(AgentMapStatus.resolve(s, now: now), .waitingOutside("CI"), "outside over thinking")
        s.helpers = 2; XCTAssertEqual(AgentMapStatus.resolve(s, now: now), .waitingOnHelpers(2), "helpers over outside")
        s.command = "make"; XCTAssertEqual(AgentMapStatus.resolve(s, now: now).kind, "running-command", "command over helpers")
        s.speaking = true; XCTAssertEqual(AgentMapStatus.resolve(s, now: now), .speaking, "speaking over command")
        s.failures = T.errorFailures; XCTAssertEqual(AgentMapStatus.resolve(s, now: now), .error, "error over speaking")
        s.needsYou = true; XCTAssertEqual(AgentMapStatus.resolve(s, now: now), .needsYou, "needs you over everything")
        var one = base; one.failures = 1
        XCTAssertEqual(AgentMapStatus.resolve(one, now: now), .idle, "one failure is not an error")
        var denied = base; denied.permissionDenied = true
        XCTAssertEqual(AgentMapStatus.resolve(denied, now: now), .error)
    }
    func testHelpersCountLiveDescendantsOnly() {
        var lead = row(.idle, quiet: 600); lead.id = "lead"
        var a = row(.thinking); a.id = "lead/agent-a"; a.parentId = "lead"
        var b = row(.thinking); b.id = "lead/agent-a/agent-b"; b.parentId = "lead/agent-a"
        var gone = row(.ended, quiet: 3600); gone.id = "lead/agent-c"; gone.parentId = "lead"
        let helpers = AgentMapStatus.liveHelpers([lead, a, b, gone], now: now)
        XCTAssertEqual(helpers["lead"], 2)
        XCTAssertEqual(helpers["lead/agent-a"], 1)
        XCTAssertEqual(status(lead, helpers: helpers["lead"] ?? 0), .waitingOnHelpers(2))
    }
    /// The Missions board: a live command or a working child session keeps a node out of grey.
    func testBoardKeepsWorkingSessionsOutOfIdle() {
        func node(_ id: String, _ state: AgentNode.State, children: [AgentNode] = []) -> AgentNode {
            AgentNode(id: id, title: id, depth: 0, role: .orchestrator, region: nil, state: state, detail: "", openPRs: 0,
                      lastActivityAt: now.timeIntervalSince1970 * 1000, children: children)
        }
        XCTAssertEqual(AgentMapSnapshot.carriedByChildren(node("p", .idle, children: [node("c", .running)])).state, .running)
        XCTAssertEqual(AgentMapSnapshot.carriedByChildren(node("p", .stalled, children: [node("c", .running)])).state, .running)
        XCTAssertEqual(AgentMapSnapshot.carriedByChildren(node("p", .idle, children: [node("c", .idle)])).state, .idle)
        var live = row(.idle, quiet: 900); live.id = "local_p"; live.runsCommand = true
        let snapshot = AgentMapSnapshot(sections: [AgentSection(id: "s", name: "S", roots: [node("local_p", .running)])])
        XCTAssertEqual(snapshot.applyingLive(LiveSessionsSnapshot(sessions: [live])).sections[0].roots[0].state, .running,
                       "A command running behind a quiet transcript is not idle")
        var resting = live; resting.runsCommand = nil; resting.isRunning = false
        XCTAssertEqual(snapshot.applyingLive(LiveSessionsSnapshot(sessions: [resting])).sections[0].roots[0].state, .idle)
    }
}
