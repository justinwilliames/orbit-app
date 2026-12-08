import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

private final class MapMagnifyEvent: NSEvent {
    override var magnification: CGFloat { 0.5 }
}

/// Synthetic delivered AppKit event; inversion describes how the device's raw
/// deltas became these deltas, never a second preference adjustment for panning.
private final class MapScrollEvent: NSEvent {
    var precise = true
    var inverted = false
    var x: CGFloat = 0
    var y: CGFloat = 0
    var modifiers: NSEvent.ModifierFlags = []
    var owner: NSWindow?
    var point = CGPoint(x: 180, y: 120)
    override var type: NSEvent.EventType { .scrollWheel }
    override var hasPreciseScrollingDeltas: Bool { precise }
    override var isDirectionInvertedFromDevice: Bool { inverted }
    override var scrollingDeltaX: CGFloat { x }
    override var scrollingDeltaY: CGFloat { y }
    override var deltaX: CGFloat { x }
    override var deltaY: CGFloat { y }
    override var modifierFlags: NSEvent.ModifierFlags { modifiers }
    override var locationInWindow: CGPoint { point }
    override var window: NSWindow? { owner }
    override var phase: NSEvent.Phase { [] }
    override var momentumPhase: NSEvent.Phase { [] }
}

private final class MapDetailEvent: NSEvent {
    var owner: NSWindow?
    var kind: NSEvent.EventType = .keyDown
    var code: UInt16 = 0
    var point = CGPoint.zero
    override var window: NSWindow? { owner }
    override var type: NSEvent.EventType { kind }
    override var keyCode: UInt16 { code }
    override var locationInWindow: CGPoint { point }
    override var charactersIgnoringModifiers: String? { "" }
    override var modifierFlags: NSEvent.ModifierFlags { [] }
}

@MainActor
final class LiveMapTests: XCTestCase {
    func testOrchestratorBetweenTurnsOwnsLiveChildAndBackgroundWork() {
        var owner = row("seat"); owner.state = .idle; owner.lastActivityAt = now.addingTimeInterval(-900)
        var child = row("seat/agent-cpu", parent: owner.id, title: "CPU fix"); child.isRunning = false
        let flow = RoutingFlowSnapshot(team: SessionSource(id: owner.id, title: "Orchestrator"))
        let active = members([owner, child], flow: flow)
        XCTAssertEqual(active.map(\.id), [owner.id, child.id])
        XCTAssertEqual(active.filter { $0.parentId == nil }.count, 1)
        XCTAssertEqual(active.filter { $0.parentId != nil }.count, 1)
        XCTAssertEqual(members([owner], flow: flow).map(\.id), [owner.id], "A running seat is an Agents row between turns")
        owner.recoveryEvidence = SessionRecoveryEvidence(backgroundJobs: ["shell"])
        XCTAssertEqual(members([owner]).map(\.id), [owner.id])
        owner.recoveryEvidence = nil; owner.lastTurnEndedAt = now
        XCTAssertEqual(members([owner]).map(\.id), [owner.id], "The process still lives after its turn ends")
        XCTAssertEqual(members([owner], at: now.addingTimeInterval(300)).map(\.id), [owner.id])
        owner.isRunning = false; owner.state = .ended
        XCTAssertTrue(members([owner]).isEmpty, "An ended turn without a process leaves Agents and map")
    }

    func testInstanceLabelsFanAndExpandableTypeCount() async throws {
        var children = [row("parent/agent-cpu", parent: "parent", title: "CPU fix"), row("parent/agent-ui", parent: "parent", title: "UI fix"), row("parent/agent-build", parent: "parent", title: "Build fix"), row("parent/agent-review", parent: "parent", title: "Review"), row("parent/agent-ops", parent: "parent", title: "Platform")]
        for i in children.indices { children[i].droneCategory = i < 3 ? "nova" : i == 3 ? "sentinel" : "atlas" }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let process = try XCTUnwrap(SessionProcess.parse(pid: 100, arguments: ["claude", "--resume", "parent"]))
        let engine = LiveSessions(home: root, processProvider: { [process] })
        await engine.refreshAndWait(now: now)
        for child in children {
            await engine.hook("SubagentStart", body: ["session_id": "parent", "agent_id": String(child.id.split(separator: "/").last!), "description": child.title, "category": child.droneCategory!], now: now)
        }
        let published = await engine.snapshot(now: now)
        let fromReader = LiveMapScene(rows: LiveMapGraph.rows(flow: .init(), live: published, missions: .init(), at: now))
        XCTAssertEqual(fromReader.nodes.filter { $0.category == "nova" }.map(\.title), ["Nova · Build fix", "Nova · CPU fix", "Nova · UI fix"])
        await engine.stop()
        let scene = LiveMapScene(rows: [row("parent")] + children)
        XCTAssertEqual(scene.nodes.filter { $0.parent == "parent" }.count, 5)
        XCTAssertEqual(scene.nodes.filter { $0.category == "nova" }.map(\.title), ["Nova · Build fix", "Nova · CPU fix", "Nova · UI fix"])
        for i in 3..<9 { var child = row("parent/agent-nova-\(i)", parent: "parent", title: "Task \(i)"); child.droneCategory = "nova"; children.append(child) }
        let collapsed = LiveMapScene(rows: [row("parent")] + children)
        let group = try XCTUnwrap(collapsed.nodes.first { $0.title == "Nova ×9" })
        XCTAssertEqual(collapsed.collapsedGroups[group.id]?.count, 9)
        let expanded = LiveMapScene(rows: [row("parent")] + children, expanded: [group.id])
        XCTAssertEqual(expanded.nodes.filter { $0.parent == "parent" }.count, 11)
        XCTAssertEqual(expanded.presentation(scale: 1, zoom: 1).nodes.filter { $0.node.parent == "parent" }.count, 11)
    }

    func testSnapshotDiffNeverLosesCentreAndFadesEachInstance() throws {
        var scene = LiveMapScene(rows: [])
        let viewport = CGRect(x: 0, y: 0, width: 1440, height: 900)
        for index in 0..<8 {
            let at = now.addingTimeInterval(Double(index))
            let rows = index.isMultiple(of: 2) ? [row("parent"), row("child", parent: "parent")] : []
            scene = LiveMapScene(rows: rows).reconciling(scene, at: at)
            for elapsed in [0.0, 0.1, 0.399, 0.4] {
                let frame = at.addingTimeInterval(elapsed)
                let core = try XCTUnwrap(scene.nodes.first { $0.id == LiveMapGraph.centreID })
                XCTAssertEqual(scene.opacity(core.id, at: frame), 1)
                let fit = LiveMapTransform.fit(scene: scene, in: viewport)
                XCTAssertEqual(fit.screen(CGPoint(x: core.face.midX, y: core.face.midY)), CGPoint(x: viewport.midX, y: viewport.midY))
                XCTAssertGreaterThan(scene.nodes.filter { scene.opacity($0.id, at: frame) > 0 }.count, 0)
            }
            scene = scene.settled()
            XCTAssertEqual(scene.nodes.count, rows.count + 1)
        }
        XCTAssertEqual(scene.nodes.first?.title, "Idle")
        let active = LiveMapScene(rows: [row("parent")])
        let leaving = LiveMapScene(rows: []).reconciling(active, at: now)
        XCTAssertEqual(leaving.opacity("parent", at: now.addingTimeInterval(0.2)), 0.5, accuracy: 0.001)
        let arriving = active.reconciling(LiveMapScene(rows: []), at: now)
        XCTAssertEqual(arriving.opacity("parent", at: now.addingTimeInterval(0.2)), 0.5, accuracy: 0.001)
    }

    func testFailedAndEmptyFetchRetainLastStateWithTenSecondStaleClock() {
        var health = LiveMapFetchState()
        let snapshot = engineSnapshot([row("parent")])
        XCTAssertEqual(health.receive(snapshot, at: now), snapshot)
        XCTAssertNil(health.receive(.init(readerError: "offline"), at: now))
        XCTAssertEqual(health.lastSnapshot, snapshot)
        XCTAssertFalse(health.stale(at: now.addingTimeInterval(9.999)))
        XCTAssertTrue(health.stale(at: now.addingTimeInterval(10)))
        XCTAssertNil(health.receive(.init(), at: now.addingTimeInterval(11)))
        XCTAssertEqual(health.lastSnapshot, snapshot)
        XCTAssertEqual(mapIDs(health.lastSnapshot!), ["parent"], "Failed and empty fetches retain map and Agents membership")
        var idle = row("parent"); idle.state = .idle
        XCTAssertNotNil(health.receive(engineSnapshot([idle]), at: now.addingTimeInterval(12)))
        XCTAssertFalse(health.stale(at: now.addingTimeInterval(30)))
        XCTAssertEqual(mapIDs(health.lastSnapshot!), [idle.id], "A successful idle reading keeps its running Agents row")
    }

    func testCodexProcessTreeAppearsUnderLaunchingSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = try XCTUnwrap(SessionProcess.parse(pid: 100, arguments: ["claude", "--resume", "parent-fixture"]))
        let worker = try XCTUnwrap(SessionProcess.parse(pid: 300, arguments: ["codex", "exec", "--model", "sample", "Build CPU fix\nMore detail"]))
        let processes = SessionProcessProbe.attachingWorkers([owner, worker], parents: [300: 200, 200: 100, 100: 1])
        XCTAssertEqual(processes[1].ownerPID, 100)
        let engine = LiveSessions(home: root, processProvider: { processes })
        await engine.refreshAndWait(now: now)
        let snapshot = await engine.snapshot()
        let child = try XCTUnwrap(snapshot.sessions.first { $0.cliPID == 300 })
        XCTAssertEqual(child.parentId, "parent-fixture")
        // A headless worker is never named from its prompt (rule of 7 Dec): no title or description gives a helper name.
        let parentRow = try XCTUnwrap(snapshot.sessions.first { $0.id == "parent-fixture" })
        XCTAssertEqual(child.title, "Nova · " + parentRow.displayTitle + " helper")
        XCTAssertFalse(child.title.contains("Build CPU fix"))
        XCTAssertEqual(child.castCategory, "nova")
        XCTAssertEqual(LiveMapGraph.title(child), child.displayTitle)
        let rows = LiveMapGraph.rows(flow: .init(), live: snapshot, missions: .init(), at: now)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.map(\.id), snapshot.breakdown.rows.map(\.id))
        await engine.stop()
    }

    func testRelativeAgesAtEveryUnitBoundaryAndSharedSessionLabels() {
        let cases: [(Double, String)] = [
            (-1, "just now"), (0, "just now"), (59.999, "just now"), (60, "1m ago"),
            (240, "4m ago"), (3599.999, "59m ago"), (3600, "1h ago"),
            (86400, "24h ago"), (38 * 3600, "38h ago"), (172799.999, "47h ago"),
            (172800, "2d ago"), (34 * 86400 - 0.001, "33d ago"), (34 * 86400, "34d ago")
        ]
        for (seconds, expected) in cases {
            let date = now.addingTimeInterval(-seconds)
            XCTAssertEqual(RelativeAge.label(since: date, now: now), expected, "age=\(seconds)")
            var session = row("age"); session.lastActivityAt = date
            XCTAssertEqual(session.updatedLabel(now: now), "updated " + expected)
            XCTAssertEqual(SessionActivityPresentation(activity: .working, lastActivityAt: date).timeLabel(now: now), "updated " + expected)
            XCTAssertEqual(SessionActivityPresentation(activity: .stale, lastActivityAt: date).timeLabel(now: now), "last seen " + expected)
        }
        for minutes in [1379.0, 2303, 2561, 48800] {
            let date = now.addingTimeInterval(-minutes * 60)
            XCTAssertFalse(RelativeAge.label(since: date, now: now).contains("\(Int(minutes))m"))
        }
        XCTAssertEqual(SessionActivityPresentation(activity: .stale, lastActivityAt: nil).timeLabel(now: now), "last seen time unknown")
        var ask = CompactMapFixture.ask(now: now)
        for (seconds, expected) in cases where seconds.rounded() == seconds {
            ask.since = ISO8601DateFormatter().string(from: now.addingTimeInterval(-seconds))
            XCTAssertEqual(ask.age(now: now), expected)
        }
    }

    func testDetailLayoutStaysInsideItsModuleAtEdgesAndWithBanner() {
        for size in [CGSize(width: 680, height: 360), CGSize(width: 1440, height: 900), CGSize(width: 530, height: 280)] {
            for inset: CGFloat in [48, 104] {
                for point in [CGPoint.zero, CGPoint(x: size.width, y: size.height), CGPoint(x: -1000, y: 2000)] {
                    let frame = LiveMapDetailLayout.frame(anchor: CGRect(origin: point, size: CGSize(width: 40, height: 40)), container: size, topInset: inset)
                    XCTAssertTrue(CGRect(origin: .zero, size: size).insetBy(dx: 8, dy: 8).contains(frame), "\(frame) in \(size)")
                    XCTAssertGreaterThanOrEqual(frame.minY, inset)
                }
            }
        }
    }

    func testCompactListUsesActiveMembershipAndOpensSessionWithoutDetails() async throws {
        guard UISnapshotMode.enabled else { throw XCTSkip("Use isolated UI snapshot mode") }
        _ = NSApplication.shared
        let now = Date(), snapshot = CompactMapFixture.snapshot(now: now)
        LiveSessionStore.shared.installUISnapshot(snapshot)
        let attention = InboxSnapshot(asks: [CompactMapFixture.ask(now: now)])
        AnswerInbox.shared.installUISnapshot(attention)
        defer { LiveSessionStore.shared.installUISnapshot(.init()); AnswerInbox.shared.installUISnapshot(.init()) }
        let members = LiveMapGraph.rows(flow: .init(), live: snapshot, missions: .init(), at: now)
        XCTAssertEqual(members.filter { $0.parentId == nil }.count, 31)
        XCTAssertEqual(members.filter { $0.parentId != nil }.count, 2)
        var opened: [String] = []
        let node = AgentNode(id: "sample-00", title: "Sample task 00", depth: 0, role: .orchestrator, region: nil,
            state: .running, detail: "Testing", openPRs: 0, lastActivityAt: now.timeIntervalSince1970 * 1000, children: [])
        let metadata = AgentMapSnapshot(sections: [.init(id: "samples", name: "Samples", roots: [node])])
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 530, height: 320), styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView.frameSized(rootView: LiveMapView(flow: .init(), metadata: metadata, visible: true, open: { opened.append($0.id) }))
        window.simulatedOcclusion = .visible
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        try await settleMap(window)
        let text = UISnapshotHarness.visibleText(in: window)
        XCTAssertTrue(text.contains("sample task 00"), text)
        XCTAssertTrue(text.contains("31 sessions · 2 agents"), text)
        XCTAssertFalse(text.contains("waiting on you"), text)
        XCTAssertFalse(text.contains("stale sample"), text)
        XCTAssertFalse(text.contains("agent details"), text)
        XCTAssertTrue(mapDescendants(host).compactMap { $0 as? ModuleDetailDismissal.Probe }.isEmpty)
        let button = try XCTUnwrap(mapAX(host).first { ($0.accessibilityLabel?() ?? "").contains("Sample task 00") && $0.accessibilityRole?() == .button })
        XCTAssertTrue(button.accessibilityPerformPress?() == true)
        try await settleMap(window)
        XCTAssertEqual(opened, ["sample-00"])
        XCTAssertFalse(UISnapshotHarness.visibleText(in: window).contains("agent details"))
        XCTAssertEqual(AnswerInbox.shared.snapshot.needsYou.count, 1, "Waiting work remains in Needs you")
        let scroll = try XCTUnwrap(mapDescendants(host).compactMap { $0 as? NSScrollView }.first)
        scroll.documentView?.scroll(.init(x: 0, y: 10000))
        try await settleMap(window)
        let bottom = UISnapshotHarness.visibleText(in: window)
        XCTAssertFalse(bottom.contains("stale sample"), bottom)
        XCTAssertFalse(bottom.contains("waiting on you"), bottom)
        // Actual wall-clock expiry without another published reader snapshot.
        var expiring = snapshot.sessions[0]; expiring.state = .idle; expiring.lastTurnEndedAt = Date().addingTimeInterval(-299.8)
        LiveSessionStore.shared.installUISnapshot(.init(sessions: [expiring]))
        try await SafeSleep.sleep(.milliseconds(450))
        try await settleMap(window)
        XCTAssertTrue(UISnapshotHarness.visibleText(in: window).contains("idle"))
        XCTAssertFalse(UISnapshotHarness.visibleText(in: window).contains("no active sessions"))
        XCTAssertEqual(mapDescendants(host).compactMap { $0 as? LiveMapInput.InputView }.count, 1, "The idle centre stays painted even in a compact column")
    }

    func testGraphDetailsDismissAndNeverSurviveCompactOrListMode() async throws {
        guard UISnapshotMode.enabled else { throw XCTSkip("Use isolated UI snapshot mode") }
        _ = NSApplication.shared
        var sample = row("sample"); sample.lastActivityAt = Date()
        sample.status = String(repeating: "Sample status with enough detail to require internal scrolling. ", count: 40)
        LiveSessionStore.shared.installUISnapshot(.init(sessions: [sample]))
        AnswerInbox.shared.installUISnapshot(.init())
        defer { LiveSessionStore.shared.installUISnapshot(.init()) }
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView.frameSized(rootView: LiveMapView(flow: .init(), metadata: .init(), visible: true, open: { _ in }))
        window.simulatedOcclusion = .visible
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        try await settleMap(window)
        func event(_ code: UInt16) throws -> NSEvent {
            let event = MapDetailEvent(); event.owner = window; event.code = code
            return event
        }
        func show() async throws -> ModuleDetailDismissal.Probe {
            let input = try XCTUnwrap(mapDescendants(host).compactMap { $0 as? LiveMapInput.InputView }.first)
            XCTAssertTrue(input.input?.key(try event(48)) == true)
            XCTAssertTrue(input.input?.key(try event(36)) == true)
            try await settleMap(window)
            let probe = try XCTUnwrap(mapDescendants(host).compactMap { $0 as? ModuleDetailDismissal.Probe }.first,
                "Expected a mounted inline detail dismissal probe")
            XCTAssertTrue(host.bounds.contains(probe.convert(probe.bounds, to: host)))
            XCTAssertTrue(UISnapshotHarness.visibleText(in: window).contains("close agent details"))
            return probe
        }
        let first = try await show()
        XCTAssertNil(first.handle(try event(53)), "Esc also works when focus is inside detail controls")
        try await settleMap(window)
        XCTAssertFalse(UISnapshotHarness.visibleText(in: window).contains("agent details"))
        let second = try await show()
        let inside = second.convert(CGPoint(x: second.bounds.midX, y: second.bounds.midY), to: nil)
        func click(_ location: CGPoint) throws -> NSEvent {
            let event = MapDetailEvent(); event.owner = window; event.kind = .leftMouseDown; event.point = location
            return event
        }
        XCTAssertNotNil(second.handle(try click(inside)))
        try await settleMap(window)
        XCTAssertTrue(UISnapshotHarness.visibleText(in: window).contains("agent details"))
        XCTAssertNotNil(second.handle(try click(CGPoint(x: 2, y: 2))), "Outside click must reach its destination")
        try await settleMap(window)
        XCTAssertFalse(UISnapshotHarness.visibleText(in: window).contains("agent details"))
        _ = try await show()
        let close = try XCTUnwrap(mapAX(host).first { $0.accessibilityLabel?() == "Close agent details" })
        XCTAssertTrue(close.accessibilityPerformPress?() == true)
        try await settleMap(window)
        XCTAssertFalse(UISnapshotHarness.visibleText(in: window).contains("agent details"))
        _ = try await show()
        window.setContentSize(CGSize(width: 530, height: 320))
        try await settleMap(window)
        XCTAssertFalse(UISnapshotHarness.visibleText(in: window).contains("agent details"))
        window.setContentSize(CGSize(width: 900, height: 500))
        try await settleMap(window)
        XCTAssertFalse(UISnapshotHarness.visibleText(in: window).contains("agent details"), "No surprise detail after re-expanding")
        _ = try await show()
        let list = try XCTUnwrap(mapAX(host).first { $0.accessibilityLabel?() == "List" })
        XCTAssertTrue(list.accessibilityPerformPress?() == true)
        try await settleMap(window)
        XCTAssertFalse(UISnapshotHarness.visibleText(in: window).contains("agent details"))
        let hide = try XCTUnwrap(mapAX(host).first { $0.accessibilityLabel?() == "Hide list" })
        XCTAssertTrue(hide.accessibilityPerformPress?() == true)
        try await settleMap(window)
        XCTAssertFalse(UISnapshotHarness.visibleText(in: window).contains("agent details"), "Closing the list must not resurrect details")
        _ = try await show()
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        try await settleMap(window)
        XCTAssertFalse(UISnapshotHarness.visibleText(in: window).contains("agent details"))
        _ = try await show()
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        try await settleMap(window)
        XCTAssertFalse(UISnapshotHarness.visibleText(in: window).contains("agent details"), "Clicking outside the app dismisses details too")
    }

    func testCountChipFitsNarrowColumnAndExposesFullTextOnHover() async throws {
        _ = NSApplication.shared
        for width: CGFloat in [100, 260, 530] {
            let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 32), styleMask: [.borderless], backing: .buffered, defer: false)
            let host = NSHostingView.frameSized(rootView: LiveCapsule(count: 31, agents: 50))
            window.simulatedOcclusion = .visible
            window.contentView = host; window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            try await settleMap(window)
            let chip = try XCTUnwrap(mapAX(host).first { $0.accessibilityHelp?() == "31 sessions · 50 agents" }, "width=\(width) text=" + UISnapshotHarness.visibleText(in: window) + " Labels: " + mapAX(host).map { $0.accessibilityLabel?() ?? "nil" }.joined(separator: ","))
            XCTAssertEqual(chip.accessibilityHelp?(), "31 sessions · 50 agents")
            let frame = try XCTUnwrap(chip.accessibilityFrame?())
            XCTAssertTrue(window.frame.contains(frame), "Chip must not wrap or clip vertically: \(frame)")
        }
    }

    private func mapDescendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(mapDescendants) }
    private func settleMap(_ window: OffscreenTestWindow) async throws {
        try await SafeSleep.sleep(.milliseconds(120))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    private func mapAX(_ root: AnyObject) -> [AnyObject] {
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        func walk(_ object: AnyObject, _ depth: Int) -> [AnyObject] {
            guard depth < 40 else { return [] }
            return [object] + (object.accessibilityChildren?() ?? []).flatMap { walk($0 as AnyObject, depth + 1) }
        }
        return walk(root, 0)
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func row(_ id: String, parent: String? = nil, mission: String? = nil, title: String? = nil) -> LiveSession {
        var row = LiveSession(id: id, parentId: parent, mission: mission, title: title ?? "Session \(id)", state: .tool,
            status: "Reviewing the changes", startedAt: now.addingTimeInterval(-300), lastActivityAt: now, isRunning: true)
        row.live = !row.title.isEmpty && row.isLive(at: now)
        return row
    }
    private func fixtureLive(_ flow: RoutingFlowSnapshot) -> LiveSessionsSnapshot {
        .init(sessions: flow.sources.values.map { source in
            let date = Date()
            var row = LiveSession(id: source.id, parentId: source.parentID, title: source.label, state: .tool,
                startedAt: date, lastActivityAt: date, isRunning: true)
            row.live = !row.title.isEmpty && row.isLive(at: date)
            return row
        })
    }
    private func engineSnapshot(_ rows: [LiveSession], at date: Date? = nil, readerError: String? = nil) -> LiveSessionsSnapshot {
        let date = date ?? now
        return .init(sessions: rows.map { row in
            var row = row; row.live = !row.title.isEmpty && row.isLive(at: date); return row
        }, readerError: readerError)
    }
    private func mapIDs(_ snapshot: LiveSessionsSnapshot, flow: RoutingFlowSnapshot = .init(), at date: Date? = nil, waiting: Set<String> = [], file: StaticString = #filePath, line: UInt = #line) -> [String] {
        let ids = LiveMapGraph.rows(flow: flow, live: snapshot, missions: .init(), waiting: waiting, at: date ?? now).map(\.id)
        XCTAssertEqual(ids, snapshot.breakdown.rows.map(\.id), file: file, line: line)
        return ids
    }
    private func members(_ rows: [LiveSession], flow: RoutingFlowSnapshot = .init(), at date: Date? = nil) -> [LiveSession] {
        let snapshot = engineSnapshot(rows, at: date)
        _ = mapIDs(snapshot, flow: flow, at: date)
        return snapshot.breakdown.rows
    }
    func testAgentsMembershipUsesProcessAndInjectedClock() {
        var idle = row("idle"); idle.state = .idle
        var waiting = row("waiting"); waiting.state = .waiting_on_user
        var ended = row("ended"); ended.state = .ended
        var dead = row("dead"); dead.isRunning = false; dead.state = .ended; dead.lastTurnEndedAt = now
        var old = row("old"); old.isRunning = false; old.lastActivityAt = now.addingTimeInterval(-90)
        var child = row("child", parent: "working"); child.isRunning = false
        var orphan = row("orphan", parent: "missing"); orphan.isRunning = false
        var retired = row("retired"); retired.isRetired = true
        let rows = [row("working"), child, idle, waiting, ended, dead, old, orphan, retired]
        let initial = engineSnapshot(rows)
        let expected: Set<String> = ["working", "child", "idle", "waiting", "ended", "old", "orphan", "retired"]
        XCTAssertEqual(Set(mapIDs(initial)), expected)
        XCTAssertEqual(Set(mapIDs(engineSnapshot(rows, at: now.addingTimeInterval(89.999)))), expected)
        XCTAssertEqual(Set(mapIDs(engineSnapshot(rows, at: now.addingTimeInterval(900)))), ["working", "idle", "waiting", "ended", "retired"])
        XCTAssertEqual(mapIDs(initial, waiting: ["working"]), initial.breakdown.rows.map(\.id))
        XCTAssertEqual(mapIDs(.init(sessions: initial.sessions, readerError: "stale")), initial.breakdown.rows.map(\.id))
        XCTAssertTrue(old.isLive(at: now.addingTimeInterval(509.999)))
        XCTAssertFalse(old.isLive(at: now.addingTimeInterval(510)))
        XCTAssertFalse(mapIDs(engineSnapshot(rows, at: now.addingTimeInterval(510))).contains(old.id))
        XCTAssertFalse(dead.isLive(at: now))
    }

    func testStartsWithinOneReaderRefreshAndExpiresWithInjectedClock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let process = try XCTUnwrap(SessionProcess.parse(pid: 4242, arguments: ["claude", "--resume", "clock-fixture"]))
        let engine = LiveSessions(home: root, processProvider: { [process] })
        await engine.refreshAndWait(now: now)
        let idle = await engine.snapshot(now: now)
        XCTAssertEqual(mapIDs(idle), ["clock-fixture"], "The process is live before its first tool")
        XCTAssertTrue(idle.sessions.first?.isRunning == true)
        await engine.hook("PreToolUse", body: ["session_id": "clock-fixture", "tool_name": "Read"], now: now)
        let working = await engine.snapshot(now: now)
        XCTAssertEqual(mapIDs(working), ["clock-fixture"])
        let clock0 = await engine.snapshot(now: now.addingTimeInterval(89.999))
        XCTAssertEqual(mapIDs(clock0), ["clock-fixture"])
        let clock1 = await engine.snapshot(now: now.addingTimeInterval(900))
        XCTAssertEqual(mapIDs(clock1), ["clock-fixture"])
        await engine.hook("Stop", body: ["session_id": "clock-fixture"], now: now.addingTimeInterval(1))
        let stopped = await engine.snapshot(now: now.addingTimeInterval(1))
        XCTAssertEqual(mapIDs(stopped), ["clock-fixture"], "Stop ends the turn while the process remains")
        let clock2 = await engine.snapshot(now: now.addingTimeInterval(301))
        XCTAssertEqual(mapIDs(clock2), ["clock-fixture"])
        var gone = try XCTUnwrap(stopped.sessions.first); gone.isRunning = false
        XCTAssertEqual(gone.state, .ended)
        XCTAssertFalse(gone.isLive(at: now.addingTimeInterval(1)), "Ended turn and process leave immediately")
        XCTAssertTrue(mapIDs(engineSnapshot([gone], at: now.addingTimeInterval(1))).isEmpty)
        gone.state = .idle; gone.lastActivityAt = now.addingTimeInterval(1)
        XCTAssertTrue(gone.isLive(at: now.addingTimeInterval(600.999)))
        XCTAssertFalse(gone.isLive(at: now.addingTimeInterval(601)))
        XCTAssertEqual(mapIDs(engineSnapshot([gone], at: now.addingTimeInterval(600.999))), [gone.id])
        XCTAssertTrue(mapIDs(engineSnapshot([gone], at: now.addingTimeInterval(601))).isEmpty)
        await engine.stop()
    }

    @MainActor
    func testViewportCachesFitAndPreservesPanResetAndResize() {
        let model = LiveMapViewport()
        let scene = LiveMapScene(rows: [row("fit-sample")])
        let viewport = CGRect(x: 0, y: 0, width: 1000, height: 700)
        model.update(scene: scene, viewport: viewport, animated: false)
        let fitted = model.transform
        model.update(scene: LiveMapScene(rows: [row("fit-sample")]), viewport: viewport, animated: false)
        XCTAssertEqual(model.fitComputations, 1)
        model.pan(CGSize(width: 30, height: 10))
        XCTAssertNotEqual(model.transform, fitted)
        model.fit(scene: scene, viewport: viewport, animated: false)
        XCTAssertEqual(model.transform, fitted)
        XCTAssertEqual(model.fitComputations, 1)
        model.update(scene: scene, viewport: viewport.insetBy(dx: 20, dy: 10), animated: false)
        XCTAssertEqual(model.fitComputations, 2)
    }

    func testRoutingBudgetAndObstacleCapFallBackToStraightLines() {
        let source = CGRect(x: 0, y: 0, width: 20, height: 20), target = source.offsetBy(dx: 500, dy: 0)
        let fallback = LiveMapScene.straight(from: source, to: target, clearance: 3)
        XCTAssertEqual(LiveMapScene.route(from: source, to: target, avoiding: [], clearance: 3, deadline: 0, clock: { 1 }), fallback)
        let dense = (0..<100).map { source.offsetBy(dx: CGFloat($0 + 1) * 4, dy: 0) }
        XCTAssertEqual(LiveMapScene.route(from: source, to: target, avoiding: dense, clearance: 3, deadline: 10, clock: { 1 }), fallback)
        var tick = 0.0
        let expired = LiveMapScene.route(from: source, to: target, avoiding: dense, clearance: 3, deadline: 1.004, clock: { tick += 0.0001; return 1 + tick })
        XCTAssertEqual(expired, fallback)
        XCTAssertLessThan(tick, 0.004)
    }

    func testRouteCacheAndBodyNeverInvokeRouterOnMainThread() async throws {
        guard UISnapshotMode.enabled else { throw XCTSkip("Use isolated UI snapshot mode") }
        let calls = MapRoutingCounter()
        let cache = LiveMapRouteCache { layout in
            calls.record()
            return layout.links.map { LiveMapScene.Edge(child: $0.child, points: LiveMapScene.straight(from: $0.source.rect, to: $0.target.rect, clearance: layout.clearance)) }
        }
        let scene = LiveMapScene(rows: [row("sample")])
        let layout = LiveMapRouteLayout(display: scene.presentation(scale: 1, zoom: 1), scale: 1, zoom: 1, size: CGSize(width: 1440, height: 900))
        _ = await cache.routes(for: layout)
        _ = await cache.routes(for: layout)
        XCTAssertEqual(calls.count, 1, "Unchanged layouts must hit the cache")
        _ = NSApplication.shared
        var working = row("visible"); working.title = "Visible sample"; working.lastActivityAt = Date()
        var idle = working; idle.id = "idle"; idle.title = "Hidden idle sample"; idle.state = .idle
        var waiting = working; waiting.id = "waiting"; waiting.title = "Hidden waiting sample"; waiting.state = .waiting_on_user
        LiveSessionStore.shared.installUISnapshot(.init(sessions: [working, idle, waiting]))
        AnswerInbox.shared.installUISnapshot(.init())
        defer { LiveSessionStore.shared.installUISnapshot(.init()) }
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1440, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView.frameSized(rootView: LiveMapView(flow: .init(), metadata: .init(), visible: true, open: { _ in }, routeCache: cache))
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        try await SafeSleep.sleep(.milliseconds(300))
        host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        let prepared = calls.count
        for _ in 0..<20 {
            // Re-evaluate the actual body and Canvas; no routing task key changes.
            host.rootView = LiveMapView(flow: .init(), metadata: .init(), visible: true, open: { _ in }, routeCache: cache)
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let input = try XCTUnwrap(descendants(host).compactMap { $0 as? LiveMapInput.InputView }.first)
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(input.input?.key(enter) == true, "Exercise the inline detail's presentation lookup too")
        host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        try await SafeSleep.sleep(.milliseconds(100))
        XCTAssertEqual(calls.count, prepared)
        XCTAssertFalse(calls.ranOnMain)
        let text = UISnapshotHarness.visibleText(in: window)
        XCTAssertTrue(text.contains("visible sample"), text)
        XCTAssertFalse(text.contains("hidden idle sample"), text)
        XCTAssertFalse(text.contains("hidden waiting sample"), text)
        XCTAssertFalse(text.contains("today"), text)
        XCTAssertFalse(text.contains("replay"), text)
    }

    func testListViewportFillsSpaceAndExplainsOverflow() async throws {
        _ = NSApplication.shared
        for height: CGFloat in [280, 500] {
            for count in [1, 12] {
                let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 260, height: height),
                    styleMask: [.borderless], backing: .buffered, defer: false)
                defer { window.orderOut(nil); window.contentView = nil; window.close() }
                let host = NSHostingView.frameSized(rootView: VStack(spacing: 8) {
                    LiveMapListViewport {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(0..<count, id: \.self) { index in
                                Text("Session \(index): review the complete sample layout and contrast")
                                    .fixedSize(horizontal: false, vertical: true).padding(8)
                            }
                        }
                    }
                    Text("Live footer").frame(height: 40)
                })
                window.contentView = host; window.orderFront(nil)
                try await SafeSleep.sleep(.milliseconds(120))
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
                let scroll = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }.first)
                let document = try XCTUnwrap(scroll.documentView)
                let overflowing = document.bounds.height > scroll.contentView.bounds.height
                XCTAssertEqual(overflowing, count > 1)
                let text = UISnapshotHarness.visibleText(in: window)
                XCTAssertEqual(text.contains("scroll for more"), overflowing, text)
                XCTAssertTrue(text.contains("live footer"), text)
                // Its style follows the attached mouse; what matters is that no bar shows or takes width.
                XCTAssertEqual(document.bounds.width, scroll.contentView.bounds.width, accuracy: 0.5)
                XCTAssertFalse(scroll.hasVerticalScroller)
                XCTAssertEqual(text.contains("scroll live work"), overflowing, text)
                // The footer consumes 40 points plus the stack's 8-point gap;
                // only the continuation strip may reduce the row viewport further.
                let viewportHeight = height - 48
                let scrollHeight = scroll.convert(scroll.bounds, to: host).height
                if overflowing {
                    XCTAssertGreaterThan(scrollHeight, viewportHeight - 40)
                    XCTAssertLessThan(scrollHeight, viewportHeight - 15)
                    document.scroll(CGPoint(x: 0, y: document.bounds.maxY))
                    XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
                } else {
                    XCTAssertEqual(scrollHeight, viewportHeight, accuracy: 1)
                }
                XCTAssertFalse(window.isOnAnyScreen)
                XCTAssertEqual(window.frame.origin, OffscreenTestWindow.origin)
            }
        }
    }

    func testProportionalKeylinesAtThreeZoomLevels() throws {
        for scale in [CGFloat(0.05), 0.3, 1.5] {
            for size in [CGFloat(6), 30, 56, 120, 300] {
                let pixels = LiveMapScene.keyline(size: size, scale: scale) * scale
                XCTAssertEqual(pixels, max(1, size * scale * 0.08), accuracy: 0.00001)
                XCTAssertGreaterThanOrEqual(pixels, 1)
                if size * scale * 0.08 >= 1 { XCTAssertEqual(pixels / (size * scale), 0.08, accuracy: 0.00001) }
            }
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let renderer = try String(contentsOf: root.appendingPathComponent("Sources/CommandCentre/LiveMapRenderer.swift"), encoding: .utf8)
        let strokes = renderer.components(separatedBy: "lineWidth:").dropFirst()
        XCTAssertFalse(strokes.isEmpty)
        for stroke in strokes {
            let expression = stroke.trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertTrue(expression.hasPrefix("width(") || expression.hasPrefix("keyline") || expression.hasPrefix("LiveMapScene.keyline("), expression)
        }
    }

    func testZoomCollapsesWholeFamiliesAndNamesEveryVisibleAgent() {
        let rows = [row("root")] + (0..<8).map { row("child-\($0)", parent: "root") }
        let scene = LiveMapScene(rows: rows)
        let scale = LiveMapTransform.fit(scene.bounds, in: CGRect(x: 0, y: 0, width: 1280, height: 800)).scale
        for zoom in [CGFloat(0.5), 1.5, 3, 0.5] {
            let display = scene.presentation(scale: scale * zoom, zoom: zoom)
            let kids = display.nodes.filter { $0.node.parent != nil }
            if zoom == 0.5 {
                XCTAssertTrue(kids.isEmpty)
                XCTAssertEqual(display.counts.map(\.hidden), [8])
                XCTAssertEqual(display.counts.first?.owner, "root")
            } else {
                XCTAssertEqual(kids.count, 8)
                XCTAssertTrue(display.counts.isEmpty, "+N must disappear as soon as there is room")
                XCTAssertEqual(display.expansion, 1)
                for (index, child) in kids.enumerated() {
                    XCTAssertFalse(child.stacked)
                    XCTAssertFalse(child.node.title.isEmpty)
                    XCTAssertNotNil(child.nameFrame)
                    for other in display.nodes where other.node.parent == nil { XCTAssertFalse(child.face.intersects(other.bounds)) }
                    for other in kids.dropFirst(index + 1) { XCTAssertFalse(child.face.intersects(other.face)) }
                }
            }
        }
        for zoom in stride(from: CGFloat(0.5), through: 1.3, by: 0.05) {
            let display = scene.presentation(scale: scale * zoom, zoom: zoom)
            let owner = display.nodes.first { $0.node.id == "root" }!
            for child in display.nodes where child.node.parent != nil {
                XCTAssertFalse(child.face.intersects(owner.bounds), "Fan animation must go around its parent's head and card")
            }
        }
        let middle = scene.presentation(scale: scale, zoom: 1)
        XCTAssertEqual(middle.expansion, 1)
        XCTAssertEqual(middle.edges.count, middle.nodes.count - 1)
        XCTAssertTrue(middle.nodes.filter { $0.card == nil && $0.node.id != LiveMapGraph.centreID }.allSatisfy { $0.nameFrame != nil && $0.face.width * scale >= 28 })
        XCTAssertTrue(middle.counts.isEmpty)
    }

    func testGeometryHasStraightPlaceholdersAndReadableNodesAtThreeZoomLevels() async throws {
        for fixture in ["1", "3", "8x3", "3x5"] {
            let metadata = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_CC_FIXTURE": fixture]))
            let flow = await CommandCentreFixture.flow(metadata, environment: [:])
            let scene = LiveMapScene(rows: LiveMapGraph.rows(flow: flow, live: fixtureLive(flow), missions: .init()))
            for size in [CGSize(width: 1280, height: 800), CGSize(width: 680, height: 480)] {
                let fit = LiveMapTransform.fit(scene.bounds, in: CGRect(origin: .zero, size: size))
                for zoom in [CGFloat(0.5), 1.5, 3] {
                    let display = scene.presentation(scale: fit.scale * zoom, zoom: zoom)
                    XCTAssertTrue(display.counts.isEmpty || display.expansion == 0)
                    XCTAssertEqual(display.edges.count, display.nodes.filter { $0.node.id != LiveMapGraph.centreID && !$0.stacked }.count)
                    for edge in display.edges {
                        XCTAssertGreaterThanOrEqual(edge.points.count, 2, "Missing route: \(fixture) \(zoom) \(edge.child)")
                        var renderedSegments = 0
                        edge.path.forEach { element in
                            if case .line = element { renderedSegments += 1 }
                        }
                        XCTAssertEqual(renderedSegments, edge.points.count - 1, "The actual Path must draw every routed segment")
                        XCTAssertEqual(edge.points.count, 2, "Presentation provides straight placeholders only")
                    }
                    let labels = display.nodes.compactMap(\.nameFrame)
                    for (index, label) in labels.enumerated() {
                        for other in labels.dropFirst(index + 1) { XCTAssertFalse(label.intersects(other)) }
                        for item in display.nodes { XCTAssertFalse(label.intersects(item.bounds)) }
                    }
                    if zoom == 3 { XCTAssertTrue(display.nodes.filter { $0.node.parent != nil }.allSatisfy { $0.nameFrame != nil }) }
                    if zoom > 0.5 {
                        for (index, item) in display.nodes.enumerated() {
                            for other in display.nodes.dropFirst(index + 1) { XCTAssertFalse(item.face.intersects(other.face), "\(fixture) \(zoom)") }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(LiveMapRenderer.drawOrder, [.edges, .cards, .heads, .labels])
    }

    func testAxisAlignedConnectorsAreNotCulledAsEmptyRectangles() {
        let viewport = CGRect(x: 0, y: 0, width: 100, height: 100)
        for points in [[CGPoint(x: 10, y: 10), CGPoint(x: 90, y: 10)],
                       [CGPoint(x: 10, y: 10), CGPoint(x: 10, y: 90)]] {
            let edge = LiveMapScene.Edge(child: "sample", points: points)
            XCTAssertTrue(edge.visible(in: viewport, stroke: 1))
            XCTAssertFalse(edge.visible(in: viewport.offsetBy(dx: 200, dy: 200), stroke: 1))
        }
    }

    func testConnectorDetoursAroundAnUnrelatedTile() {
        let source = CGRect(x: 0, y: 0, width: 30, height: 30)
        let target = CGRect(x: 200, y: 0, width: 30, height: 30)
        let obstacle = CGRect(x: 80, y: -20, width: 60, height: 70)
        let points = LiveMapScene.route(from: source, to: target, avoiding: [source, target, obstacle], clearance: 3)
        XCTAssertGreaterThan(points.count, 2)
        for (a, b) in zip(points, points.dropFirst()) {
            for bounds in [source, target, obstacle] { XCTAssertFalse(LiveMapScene.segment(a, b, intersects: bounds)) }
        }
        XCTAssertFalse(source.contains(points.first!)); XCTAssertFalse(target.contains(points.last!))
    }

    func testLiveProcessEvidenceMatchesAgentsAndExcludesMetadataOnlyRows() {
        let flow = RoutingFlowSnapshot(team: SessionSource(id: "seat", title: "Seat"), sources: [
            "unlinked": SessionSource(id: "unlinked", title: "Unlinked", isRunning: true, lastActivityAt: now),
            "seat": SessionSource(id: "seat", title: "Seat", isRunning: true),
            "scheduled": SessionSource(id: "scheduled", title: "Scheduled", isRunning: true, isScheduled: true)])
        let rows = LiveMapGraph.rows(flow: flow, live: engineSnapshot([row("hook"), row("seat")]), missions: MissionBoard(), at: now)
        XCTAssertEqual(Set(rows.map(\.id)), ["hook", "seat"])
        XCTAssertEqual(rows.map(\.id), engineSnapshot([row("hook"), row("seat")]).breakdown.rows.map(\.id))
        XCTAssertTrue(LiveMapGraph.rows(flow: flow, live: .init(), missions: .init(), at: now.addingTimeInterval(600)).isEmpty)
        var retained = row("unlinked"); retained.isRunning = false; retained.lastActivityAt = now.addingTimeInterval(-14 * 60)
        let failed = engineSnapshot([retained], readerError: "Reader unavailable")
        XCTAssertFalse(retained.isLive(at: now))
        XCTAssertEqual(mapIDs(failed, flow: flow), [])
        let lastKnown = LiveMapGraph.rows(flow: flow, live: failed, missions: .init(), at: now)
        XCTAssertTrue(lastKnown.isEmpty)
        XCTAssertEqual(SessionActivityPresentation(activity: .stale, lastActivityAt: retained.lastActivityAt).timeLabel(now: now), "last seen 14m ago")
    }
    func testFixturesHaveOneCentreNoCapsAndNoOverlaps() async throws {
        for fixture in ["1", "3", "8x3"] {
            let metadata = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_CC_FIXTURE": fixture]))
            let flow = await CommandCentreFixture.flow(metadata, environment: [:])
            let rows = LiveMapGraph.rows(flow: flow, live: fixtureLive(flow), missions: .init())
            let scene = LiveMapScene(rows: rows)
            XCTAssertEqual(scene.nodes.count, metadata.requestNodes.count + 1)
            XCTAssertEqual(scene.nodes.filter { $0.category == "pulsar" }.count, 1)
            XCTAssertEqual(scene.nodes.filter { $0.id == LiveMapGraph.centreID }.count, 1)
            for (index, node) in scene.nodes.enumerated() {
                XCTAssertTrue(scene.bounds.contains(node.frame), fixture)
                XCTAssertFalse(node.title.isEmpty)
                if node.parent != nil { XCTAssertEqual(node.face.width, 30) }
                for other in scene.nodes.dropFirst(index + 1) {
                    XCTAssertFalse(node.frame.intersects(other.frame), "\(fixture): \(node.id) overlaps \(other.id)")
                }
            }
            for size in [CGSize(width: 1280, height: 800), CGSize(width: 680, height: 500)] {
                let viewport = CGRect(origin: .zero, size: size)
                let fit = LiveMapTransform.fit(scene: scene, in: viewport)
                let display = scene.presentation(scale: fit.scale, zoom: 1)
                for (index, item) in display.nodes.enumerated() {
                    XCTAssertTrue(viewport.contains(fit.screen(item.node.frame)), "\(fixture): clipped \(item.node.id)")
                    let face = fit.screen(item.face)
                    XCTAssertTrue(viewport.contains(face), "\(fixture): visible face clipped")
                    for other in display.nodes.dropFirst(index + 1) {
                        XCTAssertFalse(face.intersects(fit.screen(other.face)), "\(fixture): LOD faces overlap")
                    }
                }
                let fitted = fit.screen(scene.centredBounds(scale: fit.scale, zoom: 1))
                XCTAssertLessThanOrEqual(fitted.width, viewport.width * 0.801)
                XCTAssertLessThanOrEqual(fitted.height, viewport.height * 0.801)
                XCTAssertGreaterThan(max(fitted.width / viewport.width, fitted.height / viewport.height), 0.6)
            }
        }
    }
    func testSectorBoundsOwnExactlyTheirMembersAtFit() throws {
        let scene = LiveMapScene(rows: [row("a"), row("b", parent: "a"), row("c", parent: "b"), row("d"), row("e", mission: "Archive")])
        for size in [CGSize(width: 740, height: 650), CGSize(width: 1280, height: 720)] {
            let fit = LiveMapTransform.fit(scene: scene, in: CGRect(origin: .zero, size: size))
            let display = scene.presentation(scale: fit.scale, zoom: 1)
            let sectors = scene.displayedSectors(display, scale: fit.scale)
            for sector in sectors {
                let ownership = try XCTUnwrap(scene.sectors.first { $0.id == sector.id })
                for item in display.nodes {
                    let member = ownership.members.contains(item.node.id)
                    XCTAssertEqual(sector.frame.contains(item.bounds), member, "A bounded region must own exactly its members")
                    if member, let name = item.nameFrame { XCTAssertTrue(sector.frame.contains(name)) }
                    if !member { XCTAssertFalse(sector.frame.intersects(item.bounds)) }
                    XCTAssertFalse(sector.heading.intersects(item.bounds))
                }
                for other in sectors where other.id != sector.id { XCTAssertFalse(sector.frame.intersects(other.frame)) }
            }
        }
    }

    func testSchemaTwoMissionsUseTargetsAndGroupByMissionNotSection() throws {
        let raw = Data(#"{"schema":2,"asks":[{"id":"ask-a","mission":"Accessibility","question":"Approve the colours?","target":{"session_local_id":"a"},"waiting_on":"user","state":"open"},{"id":"ask-b","mission":"Accessibility","question":"Approve the spacing?","target":{"session_local_id":"b"},"waiting_on":"user","state":"open"}]}"#.utf8)
        let asks = try MissionParser.json(raw, fallbackDate: now)
        let missions = MissionEngine.group(asks)
        XCTAssertEqual(missions.count, 1)
        XCTAssertEqual(missions.first?.sessionIDs, ["a", "b"])
        let rows = LiveMapGraph.rows(flow: .init(), live: .init(sessions: [row("a"), row("b")]), missions: MissionBoard(missions: missions), at: now)
        XCTAssertEqual(Set(rows.compactMap(\.mission)), ["Accessibility"])
        XCTAssertEqual(LiveMapScene(rows: rows, missions: MissionBoard(missions: missions)).sectors.count, 1)
    }
    func testFullTitlesMissionWeightInheritanceAndCycles() {
        let long = "Review every accessibility state and every keyboard interaction for the complete session workflow"
        let rows = [row("a", mission: "build", title: long), row("b", parent: "a"), row("c", mission: "review")]
        let graph = LiveMapGraph.rows(flow: .init(), live: .init(sessions: rows), missions: .init(), at: now)
        XCTAssertEqual(graph.first { $0.id == "b" }?.mission, "build")
        let scene = LiveMapScene(rows: graph)
        XCTAssertEqual(scene.nodes.first { $0.id == "a" }?.title, long)
        XCTAssertEqual(scene.sectors.first { $0.id == "build" }!.sweep / scene.sectors.first { $0.id == "review" }!.sweep, 2, accuracy: 0.001)
        XCTAssertEqual(LiveMapScene(rows: [row("a", parent: "b"), row("b", parent: "a")]).nodes.count, 3)
    }
    func testDefaultFitFillsDisplayedLODAndKeepsFooterClear() async throws {
        for fixture in ["1", "3", "8x3", "3x5"] {
            let metadata = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_CC_FIXTURE": fixture]))
            let flow = await CommandCentreFixture.flow(metadata, environment: [:])
            let scene = LiveMapScene(rows: LiveMapGraph.rows(flow: flow, live: fixtureLive(flow), missions: .init()))
            let size = CGSize(width: 1280, height: 800)
            let available = LiveMapView.fitViewport(size)
            let clip = LiveMapView.graphViewport(size)
            let model = LiveMapViewport()
            model.fit(scene: scene, viewport: available, animated: false)
            let display = scene.presentation(scale: model.transform.scale, zoom: model.zoom)
            let painted = model.transform.screen(scene.visibleBounds(scale: model.transform.scale, zoom: model.zoom))
            XCTAssertTrue(clip.insetBy(dx: -0.01, dy: -0.01).contains(painted), "\(fixture): default fit clips visible geometry")
            XCTAssertEqual(max(model.transform.screen(scene.centredBounds(scale: model.transform.scale, zoom: model.zoom)).width / available.width, model.transform.screen(scene.centredBounds(scale: model.transform.scale, zoom: model.zoom)).height / available.height), 0.8, accuracy: 0.08, fixture)
            let core = try XCTUnwrap(display.nodes.first { $0.node.id == LiveMapGraph.centreID })
            let centre = model.transform.screen(CGPoint(x: core.face.midX, y: core.face.midY))
            XCTAssertEqual(centre.x, available.midX, accuracy: 0.01)
            XCTAssertEqual(centre.y, available.midY, accuracy: 0.01)
            let footer = CGRect(x: 0, y: clip.maxY + 8, width: size.width, height: size.height - clip.maxY - 8)
            for edge in display.edges {
                for (a, b) in zip(edge.points, edge.points.dropFirst()) {
                    XCTAssertFalse(LiveMapScene.segment(model.transform.screen(a), model.transform.screen(b), intersects: footer), "LIVE footer must be clear of every connector")
                }
            }
            let hit = try XCTUnwrap(display.nodes.first { $0.node.id != LiveMapGraph.centreID })
            let screen = model.transform.screen(CGPoint(x: hit.face.midX, y: hit.face.midY))
            XCTAssertEqual(scene.hit(model.transform.world(screen), scale: model.transform.scale, zoom: model.zoom)?.id, hit.node.id)
        }
        XCTAssertTrue(LiveMapView.requiresList(CGSize(width: 280, height: 480)))
        XCTAssertFalse(LiveMapView.requiresList(CGSize(width: 670, height: 800)))
        XCTAssertFalse(LiveMapView.requiresList(CGSize(width: 1280, height: 800)))
    }

    func testMapFocusUsesGraphAtEveryDesktopWidthAndFitKeepsOrchestratorVisible() async throws {
        let metadata = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_CC_FIXTURE": "3"]))
        let flow = await CommandCentreFixture.flow(metadata, environment: [:])
        // Metadata alone no longer implies live work after the map hotfix.
        let live = fixtureLive(flow)
        let sessions = LiveSessionStore()
        sessions.apply(live)
        let scene = LiveMapScene(rows: LiveMapGraph.rows(flow: flow, live: live, missions: .init()))
        XCTAssertGreaterThan(scene.nodes.count, 1)
        _ = NSApplication.shared
        for width: CGFloat in [1280, 1512, 1728] {
            let frames = ModuleGeometry.frames(layout: .preset(.mapFocus), size: CGSize(width: width, height: width * 0.625 - 52))
            var size = try XCTUnwrap(frames.modules[.map]).size
            size.height -= 32 // Native module header is outside LiveMapView.
            XCTAssertLessThan(size.width, 800)
            XCTAssertFalse(LiveMapView.requiresList(size), "Map focus at \(width)")
            let transform = LiveMapTransform.fit(scene: scene, in: LiveMapView.fitViewport(size))
            let core = try XCTUnwrap(scene.nodes.first { $0.id == LiveMapGraph.centreID })
            let face = transform.screen(core.displayedFace(scale: transform.scale))
            XCTAssertTrue(LiveMapView.graphViewport(size).contains(face), "Orchestrator remains readable; dense scenes can pan")
            XCTAssertEqual(transform.screen(.zero).x, LiveMapView.fitViewport(size).midX, accuracy: 0.001)
            XCTAssertEqual(transform.screen(.zero).y, LiveMapView.fitViewport(size).midY, accuracy: 0.001)
            let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            defer { window.close() }
            window.simulatedOcclusion = .visible
            let host = NSHostingView(rootView: LiveMapView(flow: flow, metadata: metadata, visible: false, open: { _ in }, sessionStore: sessions))
            window.contentView = host; window.orderFront(nil)
            try await SafeSleep.sleep(.milliseconds(120))
            host.layoutSubtreeIfNeeded()
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            XCTAssertEqual(descendants(host).filter { $0 is LiveMapInput.InputView }.count, 1, "Graph must actually mount at \(width)")
            XCTAssertFalse(UISnapshotHarness.visibleText(in: window).contains("list view"))
            XCTAssertFalse(window.isOnAnyScreen)
        }
        XCTAssertTrue(LiveMapView.requiresList(CGSize(width: 280, height: 700)))
        XCTAssertTrue(LiveMapView.requiresList(CGSize(width: 650, height: 160)))
        XCTAssertTrue(LiveMapView.requiresList(CGSize(width: 650, height: 240), topInset: 120))
    }

    func testStaticMapOnlySchedulesMinuteAgesAndStopsWhenHidden() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let visible = Array(VisibilityTimelineSchedule(active: true, interval: 60).entries(from: now, mode: .normal).prefix(2))
        XCTAssertEqual(visible, [now, now.addingTimeInterval(60)])
        let hidden = Array(VisibilityTimelineSchedule(active: false, interval: 60).entries(from: now, mode: .normal))
        XCTAssertEqual(hidden, [now])
    }

    func testPanZoomCursorAnchorLimitsAndAutoFit() {
        let scene = LiveMapScene(rows: [row("a")]), rect = CGRect(x: 56, y: 48, width: 1000, height: 680)
        let model = LiveMapViewport(); model.fit(scene: scene, viewport: rect, animated: false)
        let original = model.transform, point = CGPoint(x: 320, y: 240), anchor = model.transform.world(CGPoint(x: 320, y: 240))
        model.zoom(2, at: point)
        XCTAssertEqual(model.transform.world(point).x, anchor.x, accuracy: 0.0001)
        XCTAssertEqual(model.transform.world(point).y, anchor.y, accuracy: 0.0001)
        model.zoom(1000, at: point); XCTAssertEqual(model.zoom, 3, accuracy: 0.0001)
        model.zoom(0.0001, at: point); XCTAssertEqual(model.zoom, 0.5, accuracy: 0.0001)
        model.pan(CGSize(width: 20, height: 30)); let adjusted = model.transform
        model.update(scene: LiveMapScene(rows: [row("a"), row("b")]), viewport: rect, animated: false)
        XCTAssertEqual(model.transform, adjusted)
        model.fit(scene: scene, viewport: rect, animated: false)
        XCTAssertEqual(model.transform, original)
        XCTAssertFalse(model.transform.userAdjusted)
    }
    func testFindCentersTheDisplayedMemberAfterSectorPacking() async throws {
        let scene = LiveMapScene(rows: [row("a", mission: "Archive"), row("b"), row("c", parent: "b")])
        let viewport = CGRect(x: 0, y: 0, width: 740, height: 650), model = LiveMapViewport()
        model.fit(scene: scene, viewport: viewport, animated: false)
        let target = try XCTUnwrap(scene.nodes.first { $0.id == "b" })
        model.jump(to: target, scene: scene, viewport: viewport)
        try await SafeSleep.sleep(.milliseconds(320))
        let displayed = try XCTUnwrap(scene.presentation(scale: model.transform.scale, zoom: model.zoom).nodes.first { $0.node.id == target.id })
        let centre = model.transform.screen(CGPoint(x: displayed.bounds.midX, y: displayed.bounds.midY))
        XCTAssertEqual(centre.x, viewport.midX, accuracy: 0.01)
        XCTAssertEqual(centre.y, viewport.midY, accuracy: 0.01)
        model.stop()
    }

    func testPrecisePanMatchesFlippedScrollDocumentGeometryForBothPreferences() throws {
        try assertPanMatchesScrollConvention(deliverWheel: false)
    }

    func testPrecisePanMatchesNativeScrollWheelForBothPreferences() throws {
        try assertPanMatchesScrollConvention(deliverWheel: true)
    }

    private func assertPanMatchesScrollConvention(deliverWheel: Bool) throws {
        let model = LiveMapViewport()
        let view = LiveMapInput.InputView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        view.input = LiveMapInput(hit: { _ in false }, select: { _ in }, fit: {},
            pan: { model.pan($0) }, zoom: { _, _ in XCTFail("Two-finger scroll must pan") }, coast: { _ in }, key: { _ in false })
        XCTAssertTrue(view.isFlipped)
        for inverted in [false, true] {
            for delta in [CGSize(width: 12, height: 24), CGSize(width: -18, height: -31)] {
                let event = MapScrollEvent()
                event.inverted = inverted; event.x = delta.width; event.y = delta.height
                if deliverWheel {
                    let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                        wheel1: Int32(delta.height), wheel2: Int32(delta.width), wheel3: 0))
                    let native = try XCTUnwrap(NSEvent(cgEvent: cg))
                    XCTAssertTrue(native.hasPreciseScrollingDeltas)
                    XCTAssertEqual(native.scrollingDeltaX, delta.width)
                    XCTAssertEqual(native.scrollingDeltaY, delta.height)
                    event.precise = native.hasPreciseScrollingDeltas
                    event.x = native.scrollingDeltaX; event.y = native.scrollingDeltaY
                }
                let offset = model.transform.offset
                // NSScrollView convention: content displacement in the flipped view
                // equals the delivered scrollingDelta. AppKit has already applied
                // the device preference; the app must never invert it a second time.
                let expected = CGPoint(x: offset.x + delta.width, y: offset.y + delta.height)
                view.scrollWheel(with: event)
                XCTAssertEqual(model.transform.offset.x, expected.x, accuracy: 0.01, "inverted=\(inverted), delta=\(delta)")
                XCTAssertEqual(model.transform.offset.y, expected.y, accuracy: 0.01, "inverted=\(inverted), delta=\(delta)")
                XCTAssertEqual(model.transform.scale, 1)
            }
        }
    }

    func testWheelAndModifiedScrollZoomAtFlippedPointerForBothPreferences() {
        let view = LiveMapInput.InputView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let model = LiveMapViewport()
        view.input = LiveMapInput(hit: { _ in false }, select: { _ in }, fit: {},
            pan: { _ in XCTFail("Wheel/modifier scroll must zoom") }, zoom: { model.zoom($0, at: $1) }, coast: { _ in }, key: { _ in false })
        for precise in [false, true] {
            for inverted in [false, true] {
                for modifiers: NSEvent.ModifierFlags in precise ? [.command, .option] : [[], .command, .option] {
                    for deviceY: CGFloat in [2, -2] {
                        let event = MapScrollEvent(); event.precise = precise; event.inverted = inverted
                        event.modifiers = modifiers; event.y = deviceY * (inverted ? -1 : 1)
                        let pointer = view.convert(event.locationInWindow, from: nil)
                        let anchor = model.transform.world(pointer), scale = model.transform.scale
                        view.scrollWheel(with: event)
                        if deviceY > 0 { XCTAssertGreaterThan(model.transform.scale, scale) }
                        else { XCTAssertLessThan(model.transform.scale, scale) }
                        XCTAssertEqual(model.transform.world(pointer).x, anchor.x, accuracy: 0.001)
                        XCTAssertEqual(model.transform.world(pointer).y, anchor.y, accuracy: 0.001)
                    }
                }
            }
        }
        let before = model.transform.scale
        view.magnify(with: MapMagnifyEvent())
        XCTAssertGreaterThan(model.transform.scale, before)
    }

    func testPinchScrollAndSliderShareAnimatedZoomAndLOD() async throws {
        let scene = LiveMapScene(rows: [row("root")] + (0..<5).map { row("child-\($0)", parent: "root") })
        let model = LiveMapViewport(), rect = CGRect(x: 0, y: 0, width: 1280, height: 800)
        model.fit(scene: scene, viewport: rect, animated: false)
        model.setZoom(0.5, at: CGPoint(x: 640, y: 400))
        let input = LiveMapInput(hit: { _ in false }, select: { _ in }, fit: {}, pan: { _ in },
            zoom: { model.zoom($0, at: $1, animated: true) }, coast: { _ in }, key: { _ in false })
        let view = LiveMapInput.InputView(); view.input = input
        let scroll = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 20, wheel2: 0, wheel3: 0))
        let scrollEvent = try XCTUnwrap(NSEvent(cgEvent: scroll))
        view.scrollWheel(with: scrollEvent)
        try await SafeSleep.sleep(.milliseconds(320))
        XCTAssertGreaterThan(model.zoom, 0.5, "Native scroll must drive animated zoom")
        // Continuous input accumulates at its pending destination; absolute slider
        // updates replace that destination instead of multiplying it repeatedly.
        model.setZoom(2, at: CGPoint(x: 640, y: 400), animated: true)
        model.setZoom(3, at: CGPoint(x: 640, y: 400), animated: true)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { XCTAssertLessThan(model.zoom, 3) }
        try await SafeSleep.sleep(.milliseconds(320))
        XCTAssertEqual(model.zoom, 3, accuracy: 0.00001)
        XCTAssertTrue(scene.presentation(scale: model.transform.scale, zoom: model.zoom).counts.isEmpty)
        let pinch = MapMagnifyEvent()
        var pinchFactors: [CGFloat] = []
        view.input?.zoom = { factor, _ in pinchFactors.append(factor) }
        view.magnify(with: pinch)
        XCTAssertEqual(pinchFactors, [1 + pinch.magnification])
        model.setZoom(0.5, at: CGPoint(x: 640, y: 400), animated: true)
        try await SafeSleep.sleep(.milliseconds(320))
        XCTAssertEqual(model.zoom, 0.5, accuracy: 0.00001)
        XCTAssertEqual(scene.presentation(scale: model.transform.scale, zoom: model.zoom).counts.first?.hidden, 5)
        model.stop()
    }

    func testFakeJSONLUpdatesTheSelectedAgentWithoutChangingLayout() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString
        let process = try XCTUnwrap(SessionProcess.parse(pid: 4242, arguments: ["claude", "--resume", id]))
        let engine = LiveSessions(home: root, processProvider: { [process] })
        let url = root.appendingPathComponent(".claude/projects/fixture/\(id).jsonl")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        func append(_ raw: [String: Any]) throws {
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: url); defer { try? handle.close() }
            try handle.seekToEnd(); var data = try JSONSerialization.data(withJSONObject: raw); data.append(10); try handle.write(contentsOf: data)
        }
        try append(["type": "agent-name", "agentName": "Review fixture", "sessionId": id])
        try append(["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: Date()),
                    "message": ["role": "assistant", "content": [["type": "tool_use", "id": "read", "name": "Read", "input": ["file_path": "notes.md"]]]]])
        await engine.refreshAndWait()
        let first = await engine.snapshot()
        let selected = id
        let rows = LiveMapGraph.rows(flow: .init(), live: first, missions: .init())
        let initial = try XCTUnwrap(rows.first { $0.id == selected })
        try append(["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: Date()),
                    "message": ["role": "assistant", "content": [["type": "tool_use", "id": "write", "name": "Write", "input": ["file_path": "report.md"]]]]])
        await engine.refreshAndWait()
        let second = await engine.snapshot()
        let next = LiveMapGraph.rows(flow: .init(), live: second, missions: .init())
        XCTAssertNotEqual(initial.status, next.first { $0.id == selected }?.status)
        XCTAssertEqual(LiveMapScene.signature(rows, missions: .init()), LiveMapScene.signature(next, missions: .init()))
        XCTAssertEqual(next.first { $0.id == selected }?.status, "Editing report.md")
    }
    func testCastAssignmentAgreesAcrossSurfacesAndHasNoRandomizedHash() {
        for id in ["alpha", "beta", "worker-gamma"] {
            let category = DroneRegistry.assignedCategory(id: id, type: "reviewer", description: "security review", toolMix: ["Read", "Grep"])
            var value = row(id); value.droneCategory = category
            XCTAssertEqual(category, DroneRegistry.assignedCategory(id: id, type: "reviewer", description: "security review", toolMix: ["Read", "Grep"]))
            XCTAssertEqual(value.castCategory, category) // Agent bar and live list's shared identity.
            XCTAssertEqual(LiveMapScene(rows: [value]).nodes.first { $0.id == id }?.category, value.castCategory)
            XCTAssertNotEqual(category, "pulsar")
        }
    }
    func testStateThresholdsAndWordBoundaryStatus() {
        var a = row("a"); a.isRunning = false
        XCTAssertEqual(a.activity(now: now.addingTimeInterval(89)), .working)
        XCTAssertEqual(a.activity(now: now.addingTimeInterval(90)), .idle)
        XCTAssertTrue(a.isLive(at: now.addingTimeInterval(599)))
        XCTAssertFalse(a.isLive(at: now.addingTimeInterval(600)))
        XCTAssertEqual(SessionStatusSentence.shortened("Reviewing build 12345678901234567890", limit: 24), "Reviewing build…")
    }
    func testCanvasHasOneInlineDetailAndNoNodeViewsOrGenericGlyphs() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let view = try String(contentsOf: sources.appendingPathComponent("CommandCentre/LiveMapView.swift"), encoding: .utf8)
        let renderer = try String(contentsOf: sources.appendingPathComponent("CommandCentre/LiveMapRenderer.swift"), encoding: .utf8)
        XCTAssertEqual(view.components(separatedBy: "Canvas {").count - 1, 1)
        for forbidden in [".popover", ".sheet", "NS" + "Panel(", "NSWindow(", "Task.sleep", "+N"] { XCTAssertFalse(view.contains(forbidden)) }
        for file in ["CommandCentre/LiveMapView.swift", "CommandCentre/LiveMapRenderer.swift", "CommandCentre/AgentBar.swift"] {
            let source = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            for glyph in ["terminal", "chevron.left.forwardslash.chevron.right", "openai", "codex-logo"] { XCTAssertFalse(source.lowercased().contains(glyph), file) }
            XCTAssertTrue(source.contains("castCategory") || source.contains("node.category"))
        }
        XCTAssertFalse(view.contains("LiveMapScene.route("))
        XCTAssertFalse(renderer.contains("LiveMapScene.route("))
        let sceneSource = try String(contentsOf: sources.appendingPathComponent("CommandCentre/LiveMapScene.swift"), encoding: .utf8)
        let presentationCode = sceneSource.components(separatedBy: "func presentation(")[1].components(separatedBy: "func visibleBounds(")[0]
        XCTAssertFalse(presentationCode.contains("Self.route("))
        XCTAssertTrue(renderer.contains("scene.presentation(scale:"))
        XCTAssertTrue(view.contains("@State private var selected: String?"))
    }
    func testNoControlBypassesTheSharedHoverStyle() throws {
        let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sourceRoot, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        for file in files {
            let code = try String(contentsOf: file, encoding: .utf8)
            XCTAssertNil(code.range(of: #"\.buttonStyle\(\.(?:plain|borderless)\)"#, options: .regularExpression), "\(file.lastPathComponent): shared hover required")
            XCTAssertFalse(code.contains(".onTap" + "Gesture"), "\(file.lastPathComponent): use a shared-style Button for click actions")
        }
    }
    func testSetupVerificationNeverTicksWithoutResultsAndSortsActionFirst() {
        let fresh = SetupVerification(id: .hooks, result: .init(passed: true, checkedAt: now, detail: "Checked"))
        let failed = SetupVerification(id: .daemon, result: .init(passed: false, checkedAt: now, detail: "Not available"))
        let unknown = SetupVerification(id: .voice)
        let stale = SetupVerification(id: .skills, result: .init(passed: true, checkedAt: now.addingTimeInterval(-86401), detail: "Old check"))
        XCTAssertFalse(unknown.isDone(at: now)); XCTAssertFalse(stale.isDone(at: now))
        XCTAssertTrue(stale.isStale(at: now)); XCTAssertEqual(stale.label(at: now), "Re-check")
        XCTAssertTrue(fresh.label(at: now).contains("Verified"))
        XCTAssertEqual(SetupVerification.count([fresh, failed, unknown, stale], at: now), "Setup · 1 of 4 done")
        XCTAssertEqual(SetupVerification.ordered([fresh, failed, unknown, stale], at: now).last?.id, .hooks)
    }
    func testTwoHundredNodeCachedCullingFrameBudget() {
        let rows = (0..<200).map { row("session-\($0)", parent: $0 % 4 == 0 ? nil : "session-\($0 - $0 % 4)") }
        let start = Date(), scene = LiveMapScene(rows: rows)
        let layoutMs = Date().timeIntervalSince(start) * 1000
        let viewport = CGRect(x: 0, y: 0, width: 1280, height: 800)
        var transform = LiveMapTransform.fit(scene.bounds, in: viewport)
        var times: [Double] = []
        for _ in 0..<120 {
            let began = Date()
            transform.pan(CGSize(width: 1, height: 0.5))
            let world = CGRect(origin: transform.world(.zero), size: CGSize(width: viewport.width / transform.scale, height: viewport.height / transform.scale))
            _ = scene.visible(in: world)
            _ = scene.hit(transform.world(CGPoint(x: 640, y: 400)))
            times.append(Date().timeIntervalSince(began) * 1000)
        }
        times.sort(); let p95 = times[Int(Double(times.count - 1) * 0.95)]
        print("LIVE_MAP_FRAME_CPU nodes=200 frames=120 layout_ms=\(layoutMs) p95_ms=\(p95) max_ms=\(times.last!) budget_ms=16.67 (layout/culling/hit-test; rendered fixture measured separately by snapshot harness)")
        XCTAssertLessThan(p95, 16.67)
        XCTAssertEqual(scene.nodes.count, 201)
    }
}

private final class MapRoutingCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    private var main = false
    func record() { lock.lock(); defer { lock.unlock() }; total += 1; main = main || Thread.isMainThread }
    var count: Int { lock.lock(); defer { lock.unlock() }; return total }
    var ranOnMain: Bool { lock.lock(); defer { lock.unlock() }; return main }
}

/// Public fixture shared by compact UI assertions and offscreen screenshot proof.
enum CompactMapFixture {
    static func snapshot(now: Date) -> LiveSessionsSnapshot {
        var rows = (0..<31).map { index in
            LiveSession(id: String(format: "sample-%02d", index), title: String(format: "Sample task %02d", index),
                state: .tool, status: "Checking the sample changes", startedAt: now.addingTimeInterval(-240),
                lastActivityAt: now.addingTimeInterval(-10), isRunning: true, live: true)
        }
        for index in 0..<2 {
            var child = rows[index]; child.id += "/agent-sample"; child.parentId = rows[index].id
            child.droneCategory = index == 0 ? "nova" : "sentinel"; child.isRunning = false
            rows.append(child)
        }
        for minutes in [48800, 2561, 2303, 1379] {
            var stale = rows[0]; stale.id = "stale-\(minutes)"; stale.title = "Stale sample \(minutes)"
            stale.state = .waiting_on_user; stale.lastActivityAt = now.addingTimeInterval(-Double(minutes) * 60)
            rows.append(stale)
        }
        var staleWork = rows[0]; staleWork.id = "stale-work"; staleWork.title = "Stale sample work"
        staleWork.state = .idle; staleWork.lastTurnEndedAt = now.addingTimeInterval(-300); rows.append(staleWork)
        var idle = rows[0]; idle.id = "idle"; idle.title = "Idle sample"; idle.state = .idle; rows.append(idle)
        return .init(sessions: rows)
    }
    static func ask(now: Date) -> InboxAsk {
        InboxAsk(id: "sample-wait", version: 1, mission: "Sample review", question: "Review the sample?", kind: .decision,
            options: ["Continue", "Revise"], target: .init(session_local_id: "stale-48800"), waiting_on: "user",
            since: ISO8601DateFormatter().string(from: now.addingTimeInterval(-48800 * 60)), state: .open,
            updatedAt: ISO8601DateFormatter().string(from: now))
    }
}
