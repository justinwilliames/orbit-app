import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

final class CommandCentreLayerTests: XCTestCase {
    func testSessionRoutesAvoidCommandKeepOuts() {
        for size in [CGSize(width: 640, height: 600), CGSize(width: 1200, height: 800), CGSize(width: 960, height: 600)] {
            for count in [1, 3, 8] {
                let targets = (0..<count).map { SessionSource(id: "fixture-\($0)") }
                let geometry = CommandCentreGeometry(size: size, targets: targets, hops: [])
                XCTAssertEqual(geometry.routes.count, geometry.points.count)
                XCTAssertEqual(geometry.packets.count, geometry.points.count)
                XCTAssertEqual(geometry.orchestrator.x, geometry.centre.x)
                XCTAssertEqual(geometry.topNodeFrames.count, 1)
                XCTAssertEqual(geometry.keepOuts.count, 1)
                for frame in geometry.topNodeFrames { XCTAssertLessThan(frame.maxY, geometry.centre.y - 48) }
                for point in geometry.points {
                    let angle = atan2(point.y - geometry.centre.y, point.x - geometry.centre.x) * 180 / .pi
                    XCTAssertTrue(angle >= -20.0001 || angle <= -159.9999, "Session entered command arc: \(angle)")
                }
                for route in geometry.routes {
                    XCTAssertGreaterThanOrEqual(route.control1.y, geometry.centre.y)
                    for sample in 0..<64 {
                        let point = route.point(Double(sample) / 63)
                        for node in [geometry.orchestrator] {
                            XCTAssertGreaterThanOrEqual(hypot(point.x - node.x, point.y - node.y), CommandCentreGeometry.keepOutRadius,
                                                       "\(size) / \(count) / \(sample)")
                        }
                    }
                }
            }
        }
    }

    @MainActor
    func testCompactSectionCardsAndUncompressedCornerControls() throws {
        let source = SessionSource(id: "section", title: "A long session title that wraps",
                                   section: "🧪 Research", sectionColor: "#8B5CF6")
        let card = CommandCentreSessionCard(source: source, status: "Working on a long status report", size: CGSize(width: 240, height: 132))
        XCTAssertEqual(card.sectionEmoji, "🧪")
        let expected = DesignTokens.castRing(for: DroneRegistry.assignedCategory(id: "🧪 Research"))
        XCTAssertEqual(NSColor(try XCTUnwrap(card.sectionAccent)).usingColorSpace(.sRGB), NSColor(expected).usingColorSpace(.sRGB))
        XCTAssertNil(CommandCentreSessionCard(source: SessionSource(id: "unknown"), status: "Working", size: card.size).sectionAccent)
        let snapshot = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "8"]))
        XCTAssertEqual(snapshot.source(for: "fixture-1")?.sectionColor, "#8B5CF6")
        for width: CGFloat in [636, 640, 720, 960, 1200, 1440, 1920] {
            for expanded in [false, true] {
                let frame = CommandCentreCardLayout.controlFrame(size: CGSize(width: width, height: 600), expanded: expanded)
                let host = NSHostingView(rootView: CommandCentreListControl(expanded: expanded, action: {}))
                XCTAssertEqual(host.fittingSize.width, frame.width)
                XCTAssertEqual(host.fittingSize.height, frame.height)
                let label = NSHostingView(rootView: Button(expanded ? "Hide list" : "List", action: {})
                    .buttonStyle(SecondaryButtonStyle()).fixedSize())
                XCTAssertLessThanOrEqual(label.fittingSize.width, frame.width)
                XCTAssertLessThanOrEqual(label.fittingSize.height, frame.height)
            }
        }
        for dark in [false, true] {
            let renderer = ImageRenderer(content: card.environment(\.colorScheme, dark ? .dark : .light))
            let image = try XCTUnwrap(renderer.nsImage)
            XCTAssertEqual(image.size, card.size)
            if let directory = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory)
                    .appendingPathComponent("command-centre-card-\(dark ? "dark" : "light").png"))
            }
        }
    }

    @MainActor
    func testEightSessionCommandCentreRendersAtCompactAndWideWidths() throws {
        let metadata = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "8"]))
        let sources = metadata.requestNodes.map { node in
            var source = metadata.source(for: node.id) ?? SessionSource(id: node.id, title: node.title)
            source.isRunning = true
            source.status = "Running"
            return source
        }
        let snapshot = RoutingFlowSnapshot(sources: Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) }))
        for width: CGFloat in [640, 1200] {
            for dark in [false, true] {
                let renderer = ImageRenderer(content: CommandCentreConstellation(snapshot: snapshot, metadata: metadata, visible: false)
                    .frame(width: width, height: 600).environment(\.colorScheme, dark ? .dark : .light))
                let image = try XCTUnwrap(renderer.nsImage)
                XCTAssertEqual(image.size, CGSize(width: width, height: 600))
                if let directory = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
                    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory)
                        .appendingPathComponent("command-centre-\(Int(width))-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }

    func testOriginalBrandAssetsHaveFullResolution() throws {
        for dark in [false, true] {
            let image = try XCTUnwrap(BrandMark.image(dark: dark))
            XCTAssertEqual(image.representations.first?.pixelsWide, 1024)
            XCTAssertEqual(image.representations.first?.pixelsHigh, 1024)
        }
    }
}

extension CommandCentreLayerTests {
    func testRealDroneAttributionKeepsIdentityAndLeavesUnknownOnCore() throws {
        var first = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "two-sessions"]))
        first.workloadNodes[0].cliIds = ["cli-a"]
        first.workloadNodes[0].workingDirectories = ["/fixture/worktree-a"]
        first.workloadNodes[1].workingDirectories = ["/fixture/worktree-b"]
        let drones = [
            DaemonAPI.InFlightDrone(agent_id: "a", category: "nova", session_id: "cli-a"),
            DaemonAPI.InFlightDrone(agent_id: "b", category: "nova", session_id: nil, session_ref: "fixture-0"),
            DaemonAPI.InFlightDrone(agent_id: "unknown", category: "sentinel", session_id: "missing")
        ]
        let result = AgentMapStore.attach(drones, to: first, codexProcesses: [
            CodexProcess(pid: 1, refs: ["cli-a"]),
            CodexProcess(pid: 2, directories: ["/fixture/worktree-b"]),
            CodexProcess(pid: 3, directories: ["/fixture/no-match"])
        ])
        XCTAssertEqual(result.activeDrones(sessionID: "fixture-0").map(\.id), ["codex:1", "subagent:a", "subagent:b"])
        XCTAssertEqual(result.activeDrones(sessionID: "fixture-1").map(\.id), ["codex:2"])
        XCTAssertEqual(result.activeDrones(sessionID: nil).map(\.id), ["codex:3", "subagent:unknown"])
        XCTAssertTrue(result.activeDrones(sessionID: nil).first?.category == nil, "Codex must not be assigned an invented character")
        first.workloadNodes[1].workingDirectories = ["/fixture/worktree-a"]
        let ambiguous = AgentMapStore.attach([], to: first, codexProcesses: [CodexProcess(pid: 4, directories: ["/fixture/worktree-a"])])
        XCTAssertNil(ambiguous.drones.first?.sessionID)
    }

    func testNamedFixturesAndDroneClustersStayInCanvasAndClearCardText() throws {
        for name in ["drones1", "drones3", "two-sessions", "traffic"] {
            let fixture = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": name]))
            XCTAssertEqual(fixture.drones.count, name == "drones3" || name == "two-sessions" ? 3 : 1)
        }
        for size in [CGSize(width: 640, height: 600), CGSize(width: 960, height: 600), CGSize(width: 1200, height: 800)] {
            for count in [1, 3, 8, 12] {
                let targets = (0..<count).map { SessionSource(id: "fixture-\($0)") }
                let geometry = CommandCentreGeometry(size: size, targets: targets, hops: [])
                var drones = targets.flatMap { target in (0..<7).map { Drone(id: target.id + "-\($0)", category: "nova", sessionID: target.id) } }
                drones.append(Drone(id: "unscoped", category: nil, sessionID: nil))
                let flights = drones.map { CommandCentrePlayback.Flight(drone: $0, started: 0) }
                let swarm = CommandCentreSwarmLayout(geometry: geometry, targets: targets, flights: flights)
                XCTAssertLessThanOrEqual(swarm.sprites.count, 16)
                XCTAssertEqual(swarm.sprites.count + swarm.badges.map(\.count).reduce(0, +), drones.count)
                for sprite in swarm.sprites {
                    for sample in 0...100 {
                        let t = Double(sample) / 100
                        let point = sprite.route.point(t)
                        let frame = CGRect(x: point.x - 10, y: point.y - 10, width: 20, height: 20)
                        XCTAssertTrue(CGRect(origin: .zero, size: size).contains(frame), "Flight left canvas: \(size), \(point)")
                        for node in [geometry.orchestrator] {
                            XCTAssertGreaterThanOrEqual(hypot(point.x - node.x, point.y - node.y), CommandCentreGeometry.keepOutRadius)
                        }
                        // Reverse comets and return flights sample the very same curve.
                        let reverse = sprite.route.point(1 - (1 - t))
                        XCTAssertEqual(point.x, reverse.x, accuracy: 0.0001)
                        XCTAssertEqual(point.y, reverse.y, accuracy: 0.0001)
                        let settled = sprite.position(at: 1 + t * 6, reduceMotion: false)
                        let settledFrame = CGRect(x: settled.x - 10, y: settled.y - 10, width: 20, height: 20)
                        XCTAssertTrue(CGRect(origin: .zero, size: size).contains(settledFrame))
                        for card in geometry.cardFrames { XCTAssertFalse(card.intersects(settledFrame), "Cluster overlaps card text") }
                    }
                    XCTAssertEqual(sprite.position(at: 0.1, reduceMotion: true), sprite.point)
                }
            }
        }
    }

    func testLaunchReturnPauseAndEventDeduplication() throws {
        let drone = Drone(id: "real", category: "nova", sessionID: "session")
        let date = Date(timeIntervalSince1970: 1000)
        var playback = CommandCentrePlayback()
        playback.setVisible(true, at: date)
        playback.sync(drones: [drone], hops: [], at: date)
        XCTAssertEqual(playback.activeFlights(at: 0).count, 1)
        playback.setVisible(false, at: date.addingTimeInterval(0.2))
        XCTAssertEqual(playback.time(at: date.addingTimeInterval(100)), 0.2, accuracy: 0.0001)
        playback.setVisible(true, at: date.addingTimeInterval(100))
        playback.sync(drones: [], hops: [], at: date.addingTimeInterval(100))
        let returning = try XCTUnwrap(playback.flights[drone.id])
        XCTAssertTrue(returning.returning)
        XCTAssertEqual(returning.launchProgress, CommandCentrePlayback.easeOutExpo(0.2 / 0.7), accuracy: 0.0001)
        XCTAssertTrue(playback.activeFlights(at: 0.91).isEmpty)
        let hops = (0..<30).map { RoutingHop(id: "event-\($0)", timestamp: date.addingTimeInterval(Double($0)), kind: $0 % 2 == 0 ? .incoming : .out, partyID: "session", summary: "") }
        playback.sync(drones: [], hops: hops, at: date.addingTimeInterval(101))
        XCTAssertEqual(playback.events.count, 20)
        let events = playback.events.map { $0.hop.id }
        playback.sync(drones: [], hops: hops, at: date.addingTimeInterval(102))
        XCTAssertEqual(playback.events.map { $0.hop.id }, events)
        XCTAssertEqual(playback.events.first?.hop.id, "event-10")
    }

    func testTrafficFixtureParsesInboundAndOutboundExactlyOnce() async throws {
        let reader = RoutingFlowReader()
        let data = CommandCentreFixture.trafficTranscript()
        let hops = await reader.parseFixture(data + data)
        XCTAssertEqual(hops.count, 2)
        XCTAssertEqual(hops.filter { $0.kind == .incoming }.count, 1)
        XCTAssertEqual(hops.filter { $0.kind == .out }.count, 1)
        XCTAssertEqual(hops.first?.droneID, "fixture-nova")
        var playback = CommandCentrePlayback()
        playback.sync(drones: [], hops: hops, at: Date())
        playback.sync(drones: [], hops: hops, at: Date())
        XCTAssertEqual(playback.events.count, 2)
        let fixture = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "traffic"]))
        let flow = await CommandCentreFixture.flow(fixture, environment: ["PULSAR_MAP_FIXTURE": "traffic"])
        XCTAssertEqual(flow.hops.count, 2)
    }

    func testBothCommandTranscriptsHaveIndependentIncrementalCursors() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        func write(_ object: Any, _ path: String) throws {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: object).write(to: url)
        }
        try write(["commandCentreSessionId": "local_seat", "chiefOfStaffSessionId": "local_team"], ".claude/command-centre.json")
        for id in ["seat", "team", "task"] {
            try write(["sessionId": "local_" + id, "cliSessionId": id, "title": id, "isRunning": true], "Library/Application Support/Claude/claude-code-sessions/a/o/local_\(id).json")
        }
        let stamp = ISO8601DateFormatter().string(from: Date())
        func line(_ id: String, to: String) throws -> Data {
            var data = try JSONSerialization.data(withJSONObject: ["uuid": id, "timestamp": stamp,
                "message": ["role": "assistant", "content": [["type": "tool_use", "id": id, "name": "SendMessage", "input": ["to": to]]]]])
            data.append(10)
            data.append(try JSONSerialization.data(withJSONObject: ["message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": "queued"]]]]))
            data.append(10)
            return data
        }
        let root = home.appendingPathComponent(".claude/projects/test")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try line("send", to: "local_task").write(to: root.appendingPathComponent("seat.jsonl"))
        try line("send", to: "local_task").write(to: root.appendingPathComponent("team.jsonl"))
        let reader = RoutingFlowReader(home: home, minimumPollInterval: 0)
        let first = await reader.read()
        XCTAssertEqual(first.hops.count, 2, "Identical local tool ids in separate transcripts remain distinct")
        let second = await reader.read()
        XCTAssertEqual(first.hops, second.hops)
        let handle = try FileHandle(forWritingTo: root.appendingPathComponent("team.jsonl"))
        try handle.seekToEnd()
        try handle.write(contentsOf: line("reply", to: "local_seat"))
        try handle.close()
        let third = await reader.read()
        XCTAssertEqual(third.hops.count, 3)
        XCTAssertEqual(third.hops.filter { $0.kind == .incoming }.first?.partyID, "local_team")
        let fourth = await reader.read()
        XCTAssertEqual(fourth.hops, third.hops)
    }
}


extension CommandCentreLayerTests {
    func testDroneSessionRefSurvivesReregistrationPersistenceAndLegacyStores() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("drones.json")
        let queue = AudioQueueActor()
        await queue.setDronesStoreOverride(url)
        await queue.addInFlightDrone(id: "a", category: "nova", sessionId: "cli", sessionRef: "host")
        await queue.addInFlightDrone(id: "a", category: "atlas")
        var snapshot = await queue.inFlightDronesDetailedSnapshot()
        XCTAssertEqual(snapshot.first?.sessionRef, "host")
        XCTAssertEqual(snapshot.first?.sessionId, "cli")
        await queue.flushPersistForTests()
        let restored = AudioQueueActor()
        await restored.setDronesStoreOverride(url)
        await restored.restoreInFlight()
        snapshot = await restored.inFlightDronesDetailedSnapshot()
        XCTAssertEqual(snapshot.first?.sessionRef, "host")
        let removed = await restored.removeInFlightDrone(id: "a")
        XCTAssertTrue(removed)
        let empty = await restored.inFlightDronesDetailedSnapshot()
        XCTAssertTrue(empty.isEmpty)
        let legacy: [String: Any] = ["old": ["category": "sentinel", "lastSeen": Date().timeIntervalSince1970, "sessionId": "cli"]]
        let legacyURL = directory.appendingPathComponent("legacy.json")
        try JSONSerialization.data(withJSONObject: legacy).write(to: legacyURL)
        let legacyQueue = AudioQueueActor()
        await legacyQueue.setDronesStoreOverride(legacyURL)
        await legacyQueue.restoreInFlight()
        let old = await legacyQueue.inFlightDronesDetailedSnapshot()
        XCTAssertNil(old.first?.sessionRef)
        XCTAssertEqual(old.first?.sessionId, "cli")
    }

    @MainActor
    func testSwarmFixturesRenderAtCompactAndWideWidths() async throws {
        for name in ["drones1", "drones3", "two-sessions", "traffic"] {
            let environment = ["PULSAR_MAP_FIXTURE": name]
            let fixture = try XCTUnwrap(CommandCentreFixture.snapshot(environment: environment))
            let flow = await CommandCentreFixture.flow(fixture, environment: environment)
            for width: CGFloat in [640, 1200] {
                let renderer = ImageRenderer(content: CommandCentreConstellation(snapshot: flow, metadata: fixture, visible: false)
                    .frame(width: width, height: 600))
                let image = try XCTUnwrap(renderer.nsImage)
                XCTAssertEqual(image.size, CGSize(width: width, height: 600))
                if let directory = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
                    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory)
                        .appendingPathComponent("command-centre-\(name)-\(Int(width)).png"))
                }
            }
        }
    }
}


extension CommandCentreLayerTests {
    func testHookSessionAttributionMatchesSayPrecedence() throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/session-ref.sh")
        for (variables, expected) in [
            (["CLAUDE_CODE_HOST_SESSION_ID": "local_host", "CLAUDE_CODE_SESSION_ID": "cli"], "host"),
            (["CLAUDE_CODE_SESSION_ID": "cli"], "cli"),
            ([String: String](), "payload")
        ] {
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", "source \"$1\"; pulsar_session_ref \"$(cat)\"", "test", script.path]
            var environment = ProcessInfo.processInfo.environment
            for key in ["CLAUDE_CODE_HOST_SESSION_ID", "CLAUDE_CODE_SESSION_ID", "CLAUDE_SESSION_ID"] { environment.removeValue(forKey: key) }
            process.environment = environment.merging(variables, uniquingKeysWith: { _, last in last })
            process.standardInput = input; process.standardOutput = output
            try process.run()
            input.fileHandleForWriting.write(Data("{\"session_id\":\"payload\"}".utf8))
            try input.fileHandleForWriting.close()
            let result = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertEqual(String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), expected)
        }
    }
}

extension CommandCentreLayerTests {
    func testTrafficUsesKnownSenderAndSharesPacketBudgetAndKeepOuts() throws {
        let targets = [SessionSource(id: "session")]
        let geometry = CommandCentreGeometry(size: CGSize(width: 640, height: 600), targets: targets, hops: [])
        let drone = Drone(id: "subagent:sender", category: "nova", sessionID: "session")
        let swarm = CommandCentreSwarmLayout(geometry: geometry, targets: targets, flights: [.init(drone: drone, started: 0)])
        let hops = (0..<20).map { index in
            RoutingHop(id: "message-\(index)", timestamp: Date(), kind: index % 2 == 0 ? .incoming : .out,
                       partyID: "session", summary: "", droneID: "sender")
        }
        let traffic = CommandCentreTrafficLayout(events: hops.map { .init(hop: $0, started: 1) }, geometry: geometry, targets: targets, swarm: swarm)
        let inbound = try XCTUnwrap(traffic.comets.first?.route)
        let sender = try XCTUnwrap(swarm.sprites.first)
        XCTAssertEqual(inbound.to, sender.position(at: 1, reduceMotion: false))
        XCTAssertEqual(traffic.comets[1].route?.to, geometry.points.first)
        XCTAssertEqual(traffic.comets.first?.card, geometry.cardFrames.first)
        XCTAssertEqual(traffic.activeCount(at: 1.5), 20)
        XCTAssertEqual(traffic.activeCount(at: 2.21), 0)
        let ambient = geometry.packets.prefix(max(0, CommandCentreGeometry.packetLimit - traffic.activeCount(at: 1.5))).count
        XCTAssertLessThanOrEqual(ambient + traffic.activeCount(at: 1.5), 24)
        for comet in traffic.comets {
            let route = try XCTUnwrap(comet.route)
            for sample in 0...400 {
                let point = route.point(Double(sample) / 400)
                for node in [geometry.orchestrator] {
                    XCTAssertGreaterThanOrEqual(hypot(point.x - node.x, point.y - node.y), CommandCentreGeometry.keepOutRadius)
                }
            }
        }
    }
}

extension CommandCentreLayerTests {
    func testSatelliteGeometryForOneThreeAndEightSessions() async throws {
        for count in [1, 3, 8] {
            for subs in 0...4 {
                let fixture = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "\(count)x\(subs)"]))
                let flow = await CommandCentreFixture.flow(fixture)
                let topology = CommandCentreSessionTopology(snapshot: flow, metadata: fixture)
                XCTAssertEqual(topology.targets.count, count)
                XCTAssertEqual(topology.children.values.flatMap { $0 }.count, count * subs)
                for size in [CGSize(width: 636, height: 600), CGSize(width: 640, height: 600), CGSize(width: 960, height: 600), CGSize(width: 1200, height: 800)] {
                    let geometry = CommandCentreGeometry(size: size, targets: topology.targets, hops: [], children: topology.children, drones: fixture.drones)
                    let missing = count * subs - geometry.satellites.reduce(0) { $0 + $1.sessionIDs.count }
                    if geometry.points.count < count || missing > 0 {
                        XCTAssertTrue(CommandCentreCardLayout.requiresList(size: size, visible: geometry.points.count, total: count, unmappedChildren: missing))
                    }
                    XCTAssertEqual(CommandCentreGeometry.canvasSize(size, children: topology.children), size, "Graphs must fit their module")
                    for (index, satellite) in geometry.satellites.enumerated() {
                        XCTAssertTrue(geometry.bounds.contains(satellite.frame))
                        for card in geometry.cardFrames { XCTAssertFalse(card.intersects(satellite.frame)) }
                        for keepOut in geometry.keepOuts { XCTAssertFalse(keepOut.intersects(satellite.occupiedFrame)) }
                        for step in 0..<720 {
                            let angle = Double(step) * .pi / 360
                            let point = CGPoint(x: geometry.centre.x + cos(angle) * geometry.outerRadius,
                                                y: geometry.centre.y + sin(angle) * geometry.outerRadius)
                            XCTAssertFalse(satellite.frame.contains(point))
                        }
                        for other in geometry.satellites.prefix(index) { XCTAssertFalse(other.frame.intersects(satellite.frame)) }
                        for route in geometry.routes {
                            for sample in 0...400 { XCTAssertFalse(satellite.frame.contains(route.point(Double(sample) / 400))) }
                        }
                        for other in geometry.satellites where other.id != satellite.id {
                            for sample in 0...80 { XCTAssertFalse(satellite.frame.contains(other.route.point(Double(sample) / 80))) }
                        }
                    }
                }
            }
        }
    }

    func testSatelliteOverflowAndChildDroneAttribution() async throws {
        let fixture = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "8x7"]))
        let topology = CommandCentreSessionTopology(snapshot: await CommandCentreFixture.flow(fixture), metadata: fixture)
        let geometry = CommandCentreGeometry(size: CGSize(width: 2200, height: 1600), targets: topology.targets, hops: [], children: topology.children)
        XCTAssertEqual(geometry.satellites.count, 40)
        XCTAssertEqual(geometry.satellites.filter { $0.overflow == 3 }.count, 8)
        let child = try XCTUnwrap(geometry.satellites.first { $0.overflow == 0 })
        let drone = Drone(id: "child-drone", category: "nova", sessionID: child.source.id)
        let swarm = CommandCentreSwarmLayout(geometry: geometry, targets: topology.targets, flights: [.init(drone: drone, started: 0)])
        let sprite = try XCTUnwrap(swarm.sprites.first)
        XCTAssertLessThan(hypot(sprite.point.x - child.point.x, sprite.point.y - child.point.y), 28)
        let hop = RoutingHop(id: "child-reply", timestamp: Date(), kind: .incoming, partyID: child.source.id, summary: "")
        let traffic = CommandCentreTrafficLayout(events: [.init(hop: hop, started: 0)], geometry: geometry, targets: topology.targets, swarm: swarm)
        XCTAssertEqual(traffic.comets.first?.route?.from, child.route.from)
        XCTAssertEqual(traffic.comets.first?.route?.to, child.point)
        for invalid in ["8x", "x3", "8x-1", "8x3x2"] { XCTAssertNil(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": invalid])) }
    }

    func testChildActivityUsesOwnActivityAndHonoursExclusions() throws {
        let now = Date()
        func node(_ id: String, state: AgentNode.State, children: [AgentNode] = []) -> AgentNode {
            AgentNode(id: id, title: id, depth: 0, role: .program, region: nil, state: state, detail: "", openPRs: 0,
                      lastActivityAt: 0, children: children)
        }
        let root = node("root", state: .running, children: [node("running", state: .running), node("recent", state: .idle),
            node("old", state: .idle), node("tucked", state: .running)])
        var flat = root
        flat.children = []
        let metadata = AgentMapSnapshot(sections: [.init(id: "test", name: "Test", roots: [root])], workloadNodes: [flat] + root.children)
        var flow = RoutingFlowSnapshot(sources: ["root": SessionSource(id: "root", title: "root", isRunning: true, status: "Running"),
            "running": SessionSource(id: "running", title: "running", isRunning: true, status: "Running"),
            "recent": SessionSource(id: "recent", title: "recent", lastActivityAt: now.addingTimeInterval(-599), status: "Idle"),
            "old": SessionSource(id: "old", title: "old", lastActivityAt: now.addingTimeInterval(-600), status: "Idle"),
            "tucked": SessionSource(id: "tucked", title: "tucked", isRunning: true, isTucked: true, status: "Running")], hops: [
                .init(id: "recent", timestamp: now.addingTimeInterval(-599), kind: .out, partyID: "recent", summary: ""),
                .init(id: "old", timestamp: now.addingTimeInterval(-600), kind: .out, partyID: "old", summary: "")])
        var topology = CommandCentreSessionTopology(snapshot: flow, metadata: metadata, now: now)
        XCTAssertEqual(topology.targets.map(\.id), ["root"])
        XCTAssertEqual(topology.children["root"]?.map(\.id), ["recent", "running", "tucked"])
        flow.sources["root"]?.isArchived = true
        topology = CommandCentreSessionTopology(snapshot: flow, metadata: metadata, now: now)
        XCTAssertEqual(topology.targets.map(\.id), ["recent", "running", "tucked"])
    }
}

extension CommandCentreLayerTests {
    @MainActor
    func testSatelliteCommandCentresRenderInBothAppearances() async throws {
        for name in ["1x4", "3x4", "8x3"] {
            let fixture = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": name]))
            let flow = await CommandCentreFixture.flow(fixture)
            for width: CGFloat in [640, 1200] {
                for dark in [false, true] {
                    let renderer = ImageRenderer(content: CommandCentreConstellation(snapshot: flow, metadata: fixture, visible: false)
                        .frame(width: width, height: 600).environment(\.colorScheme, dark ? .dark : .light))
                    let image = try XCTUnwrap(renderer.nsImage)
                    XCTAssertEqual(image.size, CGSize(width: width, height: 600))
                    if let directory = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
                        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory)
                            .appendingPathComponent("command-centre-\(name)-\(Int(width))-\(dark ? "dark" : "light").png"))
                    }
                }
            }
        }
    }
}

extension CommandCentreLayerTests {
    @MainActor
    func testBrandAndSeatPortraitCornersAreTransparentInBothModes() throws {
        for dark in [false, true] {
            for view in [AnyView(BrandMark(size: 76)), AnyView(BrandMark(size: 18)), AnyView(DroneFace(category: "Orchestrator", size: 56))] {
                let renderer = ImageRenderer(content: view.environment(\.colorScheme, dark ? .dark : .light))
                let image = try XCTUnwrap(renderer.nsImage)
                let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
                for (x, y) in [(0, 0), (bitmap.pixelsWide - 1, 0), (0, bitmap.pixelsHigh - 1), (bitmap.pixelsWide - 1, bitmap.pixelsHigh - 1)] {
                    XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: x, y: y)).alphaComponent, 0.05)
                }
            }
        }
    }

    func testCardsHaveEqualAngularSpacingAndAmbientPacketsReachEveryChild() async throws {
        let fixture = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "8x3"]))
        let topology = CommandCentreSessionTopology(snapshot: await CommandCentreFixture.flow(fixture), metadata: fixture)
        for size in [CGSize(width: 2200, height: 1600)] {
            let geometry = CommandCentreGeometry(size: size, targets: topology.targets, hops: [], children: topology.children)
            let angles = geometry.points.map { point -> Double in
                let angle = atan2(point.y - geometry.centre.y, point.x - geometry.centre.x) * 180 / .pi
                return angle < -20.001 ? angle + 360 : angle
            }
            for index in 1..<angles.count { XCTAssertEqual(angles[index] - angles[index - 1], 220.0 / 7, accuracy: 0.001) }
            let packets = (0..<8).flatMap { geometry.ambientPackets(at: Double($0) * 2.4, limit: 24) }
            for satellite in geometry.satellites {
                XCTAssertTrue(packets.contains { $0.route.to == satellite.point && !$0.incoming })
                XCTAssertTrue(packets.contains { $0.route.to == satellite.point && $0.incoming })
            }
            for limit in [0, 4, 24] { XCTAssertLessThanOrEqual(geometry.ambientPackets(at: 4.8, limit: limit).count, limit) }
        }
    }
}

extension CommandCentreLayerTests {
    func testSatelliteAndDroneOrbitsRemainInsideReservedSpace() async throws {
        let fixture = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "8x4"]))
        let topology = CommandCentreSessionTopology(snapshot: await CommandCentreFixture.flow(fixture), metadata: fixture)
        let geometry = CommandCentreGeometry(size: CGSize(width: 2200, height: 1600), targets: topology.targets, hops: [],
                                   children: topology.children, drones: fixture.drones)
        let swarm = CommandCentreSwarmLayout(geometry: geometry, targets: topology.targets,
                                   flights: fixture.drones.map { .init(drone: $0, started: 0) })
        XCTAssertEqual(swarm.sprites.count, 8)
        for satellite in geometry.satellites {
            XCTAssertEqual(satellite.position(at: 100, reduceMotion: true), satellite.point)
            for step in 0...80 {
                let time = Double(step) / 4
                let node = satellite.position(at: time, reduceMotion: false)
                XCTAssertTrue(satellite.occupiedFrame.contains(CGRect(x: node.x - 11, y: node.y - 11, width: 22, height: 22)))
                for sprite in swarm.sprites where sprite.flight.drone.sessionID == satellite.source.id {
                    let point = sprite.position(at: time + CommandCentrePlayback.flightDuration, reduceMotion: false)
                    let diameter = sprite.diameter
                    let frame = CGRect(x: point.x - diameter / 2, y: point.y - diameter / 2, width: diameter, height: diameter)
                    XCTAssertTrue(satellite.occupiedFrame.contains(frame))
                    for card in geometry.cardFrames { XCTAssertFalse(card.intersects(frame)) }
                    for keepOut in geometry.keepOuts { XCTAssertFalse(keepOut.intersects(frame)) }
                }
            }
        }
    }
}

private struct CommandCentreDiskFixture {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    func write(_ object: Any, to path: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    func record(_ id: String, title: String? = nil, values: [String: Any] = [:], folder: String = "a/o") throws {
        var raw: [String: Any] = ["sessionId": "local_" + id, "title": title ?? id, "isRunning": false]
        raw.merge(values, uniquingKeysWith: { _, new in new })
        try write(raw, to: "Library/Application Support/Claude/claude-code-sessions/\(folder)/local_\(id).json")
    }

    func configure() throws {
        try write(["commandCentreSessionId": "local_seat"], to: ".claude/command-centre.json")
        try record("seat", values: ["cliSessionId": "seat"])
    }

    func transcript(_ cli: String, lines: [[String: Any]], age: TimeInterval = 0) throws {
        let url = home.appendingPathComponent(".claude/projects/project/worktrees/nested/\(cli).jsonl")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try lines.reduce(into: Data()) { result, line in
            result.append(try JSONSerialization.data(withJSONObject: line)); result.append(10)
        }
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
    }

    static func send(_ id: String, to: String, result: Any = "delivered", error: Bool = false) -> [[String: Any]] {
        [["timestamp": ISO8601DateFormatter().string(from: Date()), "message": ["role": "assistant", "content": [
            ["type": "tool_use", "id": id, "name": "SendMessage", "input": ["to": to]]]]],
         ["message": ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": id, "content": result, "is_error": error]]]]]
    }
}

extension CommandCentreLayerTests {
    func testSendMessageRequiresConfirmedDeliveryAndRejectsFailures() async throws {
        let cases: [(Any, Bool, Bool)] = [
            ("Message delivered to local_real", false, true),
            ("Message queued", false, true),
            (["status": "delivered"], false, true),
            (["delivered": true, "error": false], false, true),
            (["delivered": false], false, false),
            (["status": "error", "message": "queued"], false, false),
            ([["type": "text", "text": "{\"status\":\"queued\"}"]], false, true),
            ("Not delivered", false, false), ("Session not found", false, false),
            ("Not delivered; queued retry failed", false, false),
            ("Error: message delivered to nobody", false, false),
            ("delivered", true, false), ("Attempting delivery", false, false)
        ]
        for (result, error, expected) in cases {
            let lines = CommandCentreDiskFixture.send("send", to: "local_real", result: result, error: error)
            let data = try lines.reduce(into: Data()) { $0.append(try JSONSerialization.data(withJSONObject: $1)); $0.append(10) }
            let hops = await RoutingFlowReader().parseFixture(data + data)
            XCTAssertEqual(hops.count, expected ? 1 : 0, "\(result)")
        }
        let pending = CommandCentreDiskFixture.send("pending", to: "local_real").prefix(1)
        let data = try pending.reduce(into: Data()) { $0.append(try JSONSerialization.data(withJSONObject: $1)); $0.append(10) }
        let hops = await RoutingFlowReader().parseFixture(data)
        XCTAssertTrue(hops.isEmpty)
    }

    func testUnresolvedSendIDsAreDroppedAndNeverBecomeCards() async throws {
        let fixture = CommandCentreDiskFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        try fixture.configure()
        try fixture.record("real", title: "Real work", values: ["isRunning": true, "name": "local_missing"])
        try fixture.transcript("seat", lines: CommandCentreDiskFixture.send("missing", to: "local_missing"))
        let snapshot = await RoutingFlowReader(home: fixture.home, minimumPollInterval: 0).read()
        XCTAssertTrue(snapshot.hops.isEmpty)
        XCTAssertNil(snapshot.sources["local_missing"])
        XCTAssertEqual(snapshot.targets.map(\.label), ["Real work"])
        let topology = CommandCentreSessionTopology(snapshot: snapshot, metadata: AgentMapSnapshot())
        XCTAssertEqual(topology.targets.map(\.id), ["local_real"])
    }

    func testExactIDsResolveNestedAndWorktreeRecordsAndTitledRecordsWithoutStatus() async throws {
        let fixture = CommandCentreDiskFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        try fixture.configure()
        try fixture.record("nested", title: "Nested review refresh", values: ["isRunning": true], folder: "a/o/deep/sessions")
        try fixture.record("worktree", title: "Worktree SMS webhook", values: ["isRunning": true], folder: "b/p/worktrees/branch/sessions")
        let sessionRoot = "Library/Application Support/Claude/claude-code-sessions/"
        try FileManager.default.moveItem(at: fixture.home.appendingPathComponent(sessionRoot + "b/p/worktrees/branch/sessions/local_worktree.json"),
                                        to: fixture.home.appendingPathComponent(sessionRoot + "b/p/worktrees/branch/sessions/record.json"))
        try fixture.record("untitled", title: " ", values: ["isRunning": true])
        try fixture.write(["sessionId": "local_no_status", "title": "No status yet", "lastActivityAt": Date().timeIntervalSince1970 * 1000],
                          to: "Library/Application Support/Claude/claude-code-sessions/a/o/local_no_status.json")
        try fixture.transcript("seat", lines: ["nested", "worktree", "untitled", "no_status"].flatMap {
            CommandCentreDiskFixture.send($0, to: "local_" + $0)
        })
        let snapshot = await RoutingFlowReader(home: fixture.home, minimumPollInterval: 0).read()
        // A titled, recently active record with no status still shows (its status falls back to
        // "Working"); only the untitled one is hidden. This was the 1 Dec "empty map" bug.
        XCTAssertEqual(snapshot.targets.map(\.label).sorted(), ["Nested review refresh", "No status yet", "Worktree SMS webhook"])
        XCTAssertEqual(snapshot.sources["local_no_status"]?.status, "Working")
        XCTAssertEqual(Set(snapshot.hops.compactMap(\.partyID)), ["local_nested", "local_worktree", "local_no_status"])
        // A metadata reader's fallback title/state must never create missing cards.
        let fallback = AgentNode(id: "local_no_status", title: "Untitled", depth: 0, role: .program, region: nil,
                                 state: .running, detail: "", openPRs: 0, lastActivityAt: 0, children: [])
        let topology = CommandCentreSessionTopology(snapshot: snapshot, metadata: AgentMapSnapshot(workloadNodes: [fallback]))
        XCTAssertEqual(Set(topology.targets.map(\.id)), ["local_nested", "local_worktree", "local_no_status"])
    }

    func testAllScheduledRoutineRunsAreExcludedEvenWhenRunningOrRouted() async throws {
        let fixture = CommandCentreDiskFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        try fixture.configure()
        for id in ["older", "newest"] {
            try fixture.record(id, values: ["isRunning": true, "scheduledTaskId": "routine", "createdAt": id == "older" ? 1 : 2])
        }
        try fixture.record("continued", values: ["isRunning": true, "scheduledRunContinued": true])
        try fixture.transcript("seat", lines: CommandCentreDiskFixture.send("run", to: "local_newest"))
        let snapshot = await RoutingFlowReader(home: fixture.home, minimumPollInterval: 0).read()
        XCTAssertTrue(snapshot.targets.isEmpty)
        XCTAssertTrue(snapshot.hops.isEmpty)
        var metadata = AgentMapSnapshot()
        metadata.drones = [Drone(id: "routine-drone", category: "nova", sessionID: "local_newest")]
        XCTAssertEqual(snapshot.includingDrones(metadata).targets.count, 0)
        XCTAssertEqual(CommandCentreSessionTopology(snapshot: snapshot, metadata: metadata).targets.count, 0)
    }

    func testActivityRequiresRunningOrOwnRecordOrTranscriptWithinTenMinutes() async throws {
        let fixture = CommandCentreDiskFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        try fixture.configure()
        let now = Date().timeIntervalSince1970 * 1000
        try fixture.record("running", values: ["isRunning": true, "lastActivityAt": now - 900_000])
        try fixture.record("record_recent", values: ["lastActivityAt": now - 599_000])
        try fixture.record("record_old", values: ["lastActivityAt": now - 600_000])
        try fixture.record("transcript_recent", values: ["cliSessionId": "recent"])
        try fixture.record("transcript_old", values: ["cliSessionId": "old"])
        try fixture.record("stood_down", values: ["lastActivityAt": now - 900_000])
        try fixture.transcript("recent", lines: [["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: Date().addingTimeInterval(-599)), "message": ["content": "Working"]]], age: 599)
        try fixture.transcript("old", lines: [["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: Date().addingTimeInterval(-600)), "message": ["content": "Completed"]]], age: 600)
        try fixture.transcript("seat", lines: CommandCentreDiskFixture.send("stand-down", to: "local_stood_down"))
        let snapshot = await RoutingFlowReader(home: fixture.home, minimumPollInterval: 0).read()
        XCTAssertEqual(Set(snapshot.targets.map(\.id)), ["local_running", "local_record_recent", "local_transcript_recent"])
        XCTAssertTrue(snapshot.hops.isEmpty, "A stand-down message cannot activate its idle recipient")
        XCTAssertEqual(Set(CommandCentreSessionTopology(snapshot: snapshot, metadata: AgentMapSnapshot()).targets.map(\.id)),
                       Set(snapshot.targets.map(\.id)))
    }

    func testSharedTitlePrefixesPreserveCompleteSessionIdentities() {
        let sources = [SessionSource(id: "a", title: "Pulsar session implementation review refresh"),
                       SessionSource(id: "b", title: "Pulsar session implementation SMS webhook")]
        let labels = CommandCentreTitles.labels(for: sources)
        XCTAssertEqual(labels["a"], sources[0].label)
        XCTAssertEqual(labels["b"], sources[1].label)
        XCTAssertNotEqual(labels["a"], labels["b"])
        XCTAssertEqual(CommandCentreTitles.labels(for: [sources[0]])["a"], sources[0].title)
        let duplicates = CommandCentreTitles.labels(for: [sources[0], SessionSource(id: "c", title: sources[0].title)])
        XCTAssertEqual(duplicates["a"], sources[0].title)
        XCTAssertEqual(duplicates["c"], sources[0].title)
        let longWord = String(repeating: "shared", count: 10)
        let similar = CommandCentreTitles.labels(for: [SessionSource(id: "a", title: longWord + " review refresh"),
                                                      SessionSource(id: "b", title: longWord + " SMS webhook")])
        XCTAssertEqual(similar["a"], longWord + " review refresh")
        XCTAssertEqual(similar["b"], longWord + " SMS webhook")
        let numbered = CommandCentreTitles.labels(for: (0..<12).map {
            SessionSource(id: "session-\($0)", title: "Session \($0) with a two-line descriptive title")
        })
        XCTAssertEqual(Set(numbered.values.map { String($0.prefix(12)) }).count, 12)
        let projects = ["Alpha", "Beta"].flatMap { project in
            ["review refresh", "SMS webhook"].map { task in
                SessionSource(id: project + task, title: "Pulsar \(project) implementation \(task)")
            }
        }
        let projectLabels = CommandCentreTitles.labels(for: projects)
        XCTAssertEqual(Set(projectLabels.values), Set(projects.map(\.label)))
    }

    func testBrandMarkNeverLoadsOpaqueOrbitIcon() throws {
        XCTAssertEqual(BrandMark.resourceName, "orbit-icon-white")
        for dark in [false, true] {
            let image = try XCTUnwrap(BrandMark.image(dark: dark))
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
            XCTAssertEqual(bitmap.pixelsWide, 1024)
            XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)).alphaComponent, 0.01)
        }
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/Brand/orbit-icon.png")
        XCTAssertFalse(FileManager.default.fileExists(atPath: resources.path))
    }

    func testCommandCentreFixtureAliasAndAreaName() throws {
        XCTAssertEqual(CommandCentreView.Tab.commandCentre.rawValue, "Command Centre")
        let current = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_CC_FIXTURE": "3x2"]))
        let legacy = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "3x2"]))
        XCTAssertEqual(current.requestNodes.map(\.id), legacy.requestNodes.map(\.id))
    }
}

extension CommandCentreLayerTests {
    /// The real 1 Dec case: records with no status or running flag, a stale lastActivityAt,
    /// duplicated across two account folders, no routing hop, and a live transcript.
    func testLiveTranscriptShowsSessionDespiteStaleDuplicatedRecords() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let fm = FileManager.default
        let claude = home.appendingPathComponent(".claude")
        try fm.createDirectory(at: claude.appendingPathComponent("projects/p"), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["commandCentreSessionId": "local_seat", "chiefOfStaffSessionId": "local_team"])
            .write(to: claude.appendingPathComponent("command-centre.json"))
        let stale = (Date().timeIntervalSince1970 - 50_000) * 1000
        func record(_ id: String, cli: String, title: String, activity: Double, scheduled: String? = nil) throws {
            for account in ["acct-a/org-1", "acct-b/org-2"] {
                let dir = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/\(account)")
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                var raw: [String: Any] = ["sessionId": id, "cliSessionId": cli, "title": title, "lastActivityAt": activity,
                                          "spawnedFrom": ["sessionId": "local_team"]]
                if let scheduled { raw["scheduledTaskId"] = scheduled }
                try JSONSerialization.data(withJSONObject: raw).write(to: dir.appendingPathComponent(id + ".json"))
            }
        }
        try record("local_live", cli: "cli-live", title: "Live task", activity: stale)
        try record("local_quiet", cli: "cli-quiet", title: "Quiet task", activity: stale)
        try record("local_routine", cli: "cli-routine", title: "Routine", activity: stale, scheduled: "nightly")
        let projects = claude.appendingPathComponent("projects/p")
        for cli in ["cli-live", "cli-routine", "cli-quiet"] {
            let activity = Date().addingTimeInterval(cli == "cli-quiet" ? -7200 : 0)
            var data = try JSONSerialization.data(withJSONObject: ["type": "assistant",
                "timestamp": ISO8601DateFormatter().string(from: activity), "message": ["content": "Fixture work"]])
            data.append(10)
            try data.write(to: projects.appendingPathComponent(cli + ".jsonl"))
        }
        // Conversation timestamps win in both directions: fresh mtime with old
        // conversation is idle; an old mtime with fresh conversation is live.
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: projects.appendingPathComponent("cli-live.jsonl").path)
        let snapshot = await RoutingFlowReader(home: home, minimumPollInterval: 0).read()
        XCTAssertEqual(snapshot.targets.map(\.id), ["local_live"], "live transcripts count once; scheduled runs and stale sessions stay hidden")
        XCTAssertEqual(snapshot.targets.first?.status, "Working")
    }
}


/// Opt-in, local only: runs the real reader over this Mac's own sessions and prints the active
/// set (session ids only, no titles), to compare with recently written transcripts.
final class LiveActiveSessionAudit: XCTestCase {
    func testPrintActiveSessions() async throws {
        guard ProcessInfo.processInfo.environment["PULSAR_LIVE_ACTIVE_AUDIT"] == "1" else {
            throw XCTSkip("Set PULSAR_LIVE_ACTIVE_AUDIT=1 to audit this Mac's active sessions.")
        }
        let snapshot = await RoutingFlowReader(minimumPollInterval: 0).read()
        let topology = CommandCentreSessionTopology(snapshot: snapshot, metadata: AgentMapSnapshot())
        print("AUDIT targets:", snapshot.targets.map { String($0.id.suffix(8)) }.sorted())
        print("AUDIT cards:", topology.targets.map { String($0.id.suffix(8)) }.sorted())
        print("AUDIT satellites:", topology.children.values.flatMap { $0.map { String($0.id.suffix(8)) } }.sorted())
    }
}
