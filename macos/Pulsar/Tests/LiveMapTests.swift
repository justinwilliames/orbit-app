import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

private final class MapMagnifyEvent: NSEvent {
    override var magnification: CGFloat { 0.5 }
}

@MainActor
final class LiveMapTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func row(_ id: String, parent: String? = nil, mission: String? = nil, title: String? = nil) -> LiveSession {
        LiveSession(id: id, parentId: parent, mission: mission, title: title ?? "Session \(id)", state: .tool,
            status: "Reviewing the changes", startedAt: now.addingTimeInterval(-300), lastActivityAt: now, isRunning: true, live: true)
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
                XCTAssertEqual(scroll.scrollerStyle, .overlay)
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

    func testEveryEdgeSegmentAvoidsEveryHeadAndCardAtThreeZoomLevels() async throws {
        for fixture in ["1", "3", "8x3", "3x5"] {
            let metadata = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_CC_FIXTURE": fixture]))
            let flow = await CommandCentreFixture.flow(metadata, environment: [:])
            let scene = LiveMapScene(rows: LiveMapGraph.rows(flow: flow, live: .init(), missions: .init()))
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
                        for (a, b) in zip(edge.points, edge.points.dropFirst()) {
                            for item in display.nodes {
                                let outline = LiveMapScene.keyline(size: item.face.width, scale: fit.scale * zoom) / 2
                                let bounds = item.bounds.insetBy(dx: -outline, dy: -outline)
                                XCTAssertFalse(LiveMapScene.segment(a, b, intersects: bounds), "\(fixture) zoom=\(zoom) edge=\(edge.child) crosses \(item.node.id)")
                            }
                        }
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

    func testReaderAndLiveUnionIncludesUnlinkedWorkAndExcludesSeats() {
        let flow = RoutingFlowSnapshot(team: SessionSource(id: "seat", title: "Seat"), sources: [
            "unlinked": SessionSource(id: "unlinked", title: "Unlinked", lastActivityAt: now),
            "seat": SessionSource(id: "seat", title: "Seat", isRunning: true),
            "scheduled": SessionSource(id: "scheduled", title: "Scheduled", isRunning: true, isScheduled: true)])
        let rows = LiveMapGraph.rows(flow: flow, live: LiveSessionsSnapshot(sessions: [row("hook"), row("seat")]), missions: MissionBoard(), at: now)
        XCTAssertEqual(Set(rows.map(\.id)), ["unlinked", "hook"])
        XCTAssertTrue(LiveMapGraph.rows(flow: flow, live: .init(), missions: .init(), at: now.addingTimeInterval(600)).isEmpty)
        var retained = row("unlinked"); retained.isRunning = false; retained.lastActivityAt = now.addingTimeInterval(-14 * 60)
        let failed = LiveSessionsSnapshot(sessions: [retained], readerError: "Reader unavailable")
        let lastKnown = LiveMapGraph.rows(flow: flow, live: failed, missions: .init(), at: now)
        XCTAssertEqual(lastKnown.first { $0.id == retained.id }?.lastActivityAt, retained.lastActivityAt, "Stale metadata must override the reader's active-set fallback")
        XCTAssertEqual(SessionActivityPresentation(activity: .stale, lastActivityAt: retained.lastActivityAt).timeLabel(now: now), "last seen 14m ago")
    }
    func testFixturesHaveOneCentreNoCapsAndNoOverlaps() async throws {
        for fixture in ["1", "3", "8x3"] {
            let metadata = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_CC_FIXTURE": fixture]))
            let flow = await CommandCentreFixture.flow(metadata, environment: [:])
            let rows = LiveMapGraph.rows(flow: flow, live: .init(), missions: .init())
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
                let fit = LiveMapTransform.fit(scene.bounds, in: viewport)
                let display = scene.presentation(scale: fit.scale, zoom: 1)
                for (index, item) in display.nodes.enumerated() {
                    XCTAssertTrue(viewport.contains(fit.screen(item.node.frame)), "\(fixture): clipped \(item.node.id)")
                    let face = fit.screen(item.face)
                    XCTAssertTrue(viewport.contains(face), "\(fixture): visible face clipped")
                    for other in display.nodes.dropFirst(index + 1) {
                        XCTAssertFalse(face.intersects(fit.screen(other.face)), "\(fixture): LOD faces overlap")
                    }
                }
                let fitted = fit.screen(scene.bounds)
                XCTAssertLessThanOrEqual(fitted.width, viewport.width * 0.801)
                XCTAssertLessThanOrEqual(fitted.height, viewport.height * 0.801)
                XCTAssertEqual(max(fitted.width / viewport.width, fitted.height / viewport.height), 0.8, accuracy: 0.001)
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
            let scene = LiveMapScene(rows: LiveMapGraph.rows(flow: flow, live: .init(), missions: .init()))
            let size = CGSize(width: 1280, height: 800)
            let available = LiveMapView.fitViewport(size, today: false)
            let clip = LiveMapView.graphViewport(size, today: false)
            let model = LiveMapViewport()
            model.fit(scene: scene, viewport: available, animated: false)
            let display = scene.presentation(scale: model.transform.scale, zoom: model.zoom)
            let painted = model.transform.screen(scene.visibleBounds(scale: model.transform.scale, zoom: model.zoom))
            XCTAssertTrue(clip.insetBy(dx: -0.01, dy: -0.01).contains(painted), "\(fixture): default fit clips visible geometry")
            XCTAssertEqual(max(painted.width / available.width, painted.height / available.height), 0.8, accuracy: 0.02, fixture)
            XCTAssertGreaterThan(max(painted.width / size.width, painted.height / size.height), 0.72, fixture)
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
        XCTAssertTrue(LiveMapView.requiresList(CGSize(width: 280, height: 480), scene: LiveMapScene(rows: [row("a")])))
        XCTAssertFalse(LiveMapView.requiresList(CGSize(width: 670, height: 800), scene: LiveMapScene(rows: [row("a")])))
        XCTAssertFalse(LiveMapView.requiresList(CGSize(width: 1280, height: 800), scene: LiveMapScene(rows: [row("a")])))
    }

    func testMapFocusUsesGraphAtEveryDesktopWidthAndFitContainsItsReadableGeometry() async throws {
        let metadata = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_CC_FIXTURE": "3"]))
        let flow = await CommandCentreFixture.flow(metadata, environment: [:])
        let scene = LiveMapScene(rows: LiveMapGraph.rows(flow: flow, live: .init(), missions: .init()))
        _ = NSApplication.shared
        for width: CGFloat in [1280, 1512, 1728] {
            let frames = ModuleGeometry.frames(layout: .preset(.mapFocus), size: CGSize(width: width, height: width * 0.625 - 52))
            var size = try XCTUnwrap(frames.modules[.map]).size
            size.height -= 32 // Native module header is outside LiveMapView.
            XCTAssertLessThan(size.width, 800)
            XCTAssertFalse(LiveMapView.requiresList(size, scene: scene), "Map focus at \(width)")
            let transform = LiveMapTransform.fit(scene: scene, in: LiveMapView.fitViewport(size, today: false))
            let painted = transform.screen(scene.visibleBounds(scale: transform.scale, zoom: 1))
            XCTAssertTrue(LiveMapView.graphViewport(size, today: false).insetBy(dx: -0.5, dy: -0.5).contains(painted))
            let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            defer { window.close() }
            window.simulatedOcclusion = .visible
            let host = NSHostingView(rootView: LiveMapView(flow: flow, metadata: metadata, visible: false, open: { _ in }))
            window.contentView = host; window.orderFront(nil)
            try await SafeSleep.sleep(.milliseconds(120))
            host.layoutSubtreeIfNeeded()
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            XCTAssertEqual(descendants(host).filter { $0 is LiveMapInput.InputView }.count, 1, "Graph must actually mount at \(width)")
            XCTAssertFalse(UISnapshotHarness.visibleText(in: window).contains("list view"))
            XCTAssertFalse(window.isOnAnyScreen)
        }
        XCTAssertTrue(LiveMapView.requiresList(CGSize(width: 280, height: 700), scene: scene))
        XCTAssertTrue(LiveMapView.requiresList(CGSize(width: 650, height: 160), scene: scene))
        XCTAssertTrue(LiveMapView.requiresList(CGSize(width: 650, height: 240), scene: scene, today: true, topInset: 80))
    }

    func testMapActivityClockExpiresAndStaticMapsNeverPollFrames() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let working = LiveSession(id: "working", title: "Working", state: .tool, startedAt: now, lastActivityAt: now.addingTimeInterval(-89))
        let deadline = LiveMapActivity.deadline(rows: [working], waiting: [], stale: false, speaking: false, replay: false, now: now)
        XCTAssertEqual(deadline, now.addingTimeInterval(1))
        let frames = Array(VisibilityTimelineSchedule(active: true, interval: 1.0 / 12, until: deadline).entries(from: now, mode: .normal))
        XCTAssertLessThanOrEqual(frames.count, 14)
        XCTAssertEqual(frames.last, deadline)
        for (rows, waiting, stale, replay) in [([LiveSession](), Set<String>(), false, false), ([working], ["working"], false, false), ([working], [], true, false), ([working], [], false, true)] {
            XCTAssertEqual(LiveMapActivity.deadline(rows: rows, waiting: waiting, stale: stale, speaking: false, replay: replay, now: now), now)
        }
        XCTAssertEqual(LiveMapActivity.deadline(rows: [working], waiting: [], stale: false, speaking: false, replay: false, now: deadline), deadline)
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

    func testPinchScrollAndSliderShareAnimatedZoomAndLOD() async throws {
        let scene = LiveMapScene(rows: [row("root")] + (0..<5).map { row("child-\($0)", parent: "root") })
        let model = LiveMapViewport(), rect = CGRect(x: 0, y: 0, width: 1280, height: 800)
        model.fit(scene: scene, viewport: rect, animated: false)
        model.setZoom(0.5, at: CGPoint(x: 640, y: 400))
        let input = LiveMapInput(hit: { _ in false }, select: { _ in }, fit: {}, pan: { _ in },
            zoom: { model.zoom($0, at: $1, animated: true) }, coast: { _ in }, key: { _ in false })
        let view = LiveMapInput.InputView(); view.input = input
        let scroll = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -20, wheel2: 0, wheel3: 0))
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

    func testHistoryIncrementalJSONLReplayAndSummary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = LiveMapHistory(root: root)
        var a = row("a")
        await index.record(.init(sessions: [a]), now: now)
        await index.record(.init(sessions: [a]), now: now)
        let firstRead = await index.read(now: now)
        XCTAssertEqual(firstRead.count, 1)
        a.status = "Waiting for your review"; a.state = .waiting_on_user; a.lastActivityAt = now.addingTimeInterval(10)
        await index.record(.init(sessions: [a, row("b", parent: "a")]), now: now.addingTimeInterval(10))
        let events = await index.read(now: now.addingTimeInterval(10))
        XCTAssertEqual(LiveMapHistory.rows(events, at: now).first { $0.id == "a" }?.status, "Reviewing the changes")
        XCTAssertEqual(LiveMapHistory.rows(events, at: now.addingTimeInterval(10)).first { $0.id == "a" }?.state, .waiting_on_user)
        let reopened = LiveMapHistory(root: root)
        let disk = await reopened.read(now: now.addingTimeInterval(10))
        XCTAssertEqual(events, disk)
        let summary = LiveMapHistory.summary(events, now: now.addingTimeInterval(10))
        XCTAssertEqual(summary.sessions, 1); XCTAssertEqual(summary.agents, 1); XCTAssertEqual(summary.peak, 2)
        let nextDay = await reopened.read(now: now.addingTimeInterval(86400))
        XCTAssertTrue(nextDay.isEmpty)
    }
    func testFakeJSONLUpdatesTheSelectedAgentWithoutChangingLayout() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = LiveSessions(home: root, processProvider: { [] })
        let id = UUID().uuidString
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
    func testTodayPeakDoesNotCountIdleGapsAsConcurrentWork() {
        var a = row("a"), b = row("b")
        a.lastActivityAt = now.addingTimeInterval(-3600)
        b.lastActivityAt = now
        let events = [LiveMapHistory.Event(at: a.lastActivityAt, row: a), LiveMapHistory.Event(at: now, row: b)]
        XCTAssertEqual(LiveMapHistory.summary(events, now: now).peak, 1)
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
        XCTAssertTrue(renderer.contains("scene.presentation(scale:"))
        XCTAssertTrue(view.contains("@State private var selected: String?"))
    }
    func testTodayIndexOpensWithinOneSecondAndReplayUsesBinarySearch() async {
        let index = LiveMapHistory()
        for step in 0..<20 {
            let stamp = now.addingTimeInterval(Double(step))
            let rows = (0..<200).map { value -> LiveSession in
                var current = row("s-\(value)"); current.lastActivityAt = stamp; current.status = "Reading section \(step)"; return current
            }
            await index.record(.init(sessions: rows), now: stamp)
        }
        let began = Date(), events = await index.read(now: now.addingTimeInterval(20))
        let timeline = LiveMapTimeline(events: events, now: now.addingTimeInterval(20))
        XCTAssertEqual(timeline.rows(at: now.addingTimeInterval(10)).count, 200)
        XCTAssertEqual(timeline.rows(at: now.addingTimeInterval(10)).first?.status, "Reading section 10")
        let elapsed = Date().timeIntervalSince(began)
        print("LIVE_MAP_TODAY_OPEN events=4000 sessions=200 ms=\(elapsed * 1000)")
        XCTAssertLessThan(elapsed, 1)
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
