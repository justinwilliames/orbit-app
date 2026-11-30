import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

final class MapCommandLayerTests: XCTestCase {
    func testSessionRoutesAvoidCommandKeepOuts() {
        for size in [CGSize(width: 640, height: 600), CGSize(width: 1200, height: 800), CGSize(width: 960, height: 600)] {
            for count in [1, 3, 8] {
                let targets = (0..<count).map { SessionSource(id: "fixture-\($0)") }
                let geometry = MapGeometry(size: size, targets: targets, hops: [])
                XCTAssertEqual(geometry.routes.count, count)
                XCTAssertEqual(geometry.packets.count, count)
                XCTAssertEqual((geometry.user.x + geometry.orchestrator.x) / 2, geometry.centre.x)
                for frame in geometry.topNodeFrames { XCTAssertLessThan(frame.maxY, geometry.centre.y - 48) }
                for point in geometry.points {
                    let angle = atan2(point.y - geometry.centre.y, point.x - geometry.centre.x) * 180 / .pi
                    XCTAssertTrue(angle >= -20.0001 || angle <= -159.9999, "Session entered command arc: \(angle)")
                }
                for route in geometry.routes {
                    XCTAssertGreaterThanOrEqual(route.control1.y, geometry.centre.y)
                    for sample in 0..<64 {
                        let point = route.point(Double(sample) / 63)
                        for node in [geometry.user, geometry.orchestrator] {
                            XCTAssertGreaterThanOrEqual(hypot(point.x - node.x, point.y - node.y), MapGeometry.keepOutRadius,
                                                       "\(size) / \(count) / \(sample)")
                        }
                    }
                }
            }
        }
    }

    @MainActor
    func testCompactSectionCardsAndUncompressedCornerControls() throws {
        let source = SessionSource(id: "section", title: "A long session title that must truncate",
                                   section: "🧪 Research", sectionColor: "#8B5CF6")
        let card = MapSessionCard(source: source, status: "Working on a long status report", size: CGSize(width: 156, height: 56))
        XCTAssertEqual(card.sectionEmoji, "🧪")
        XCTAssertEqual(card.sectionAccent, Color(hex: "#8B5CF6"))
        XCTAssertNil(MapSessionCard(source: SessionSource(id: "unknown"), status: "Working", size: card.size).sectionAccent)
        let snapshot = try XCTUnwrap(MapFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "8"]))
        XCTAssertEqual(snapshot.source(for: "fixture-1")?.sectionColor, "#8B5CF6")
        for width: CGFloat in [636, 640, 720, 960, 1200, 1440, 1920] {
            for expanded in [false, true] {
                let frame = MapCardLayout.controlFrame(size: CGSize(width: width, height: 600), expanded: expanded)
                let host = NSHostingView(rootView: MapListControl(expanded: expanded, action: {}))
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
                    .appendingPathComponent("map-card-\(dark ? "dark" : "light").png"))
            }
        }
    }

    @MainActor
    func testEightSessionMapRendersAtCompactAndWideWidths() throws {
        let metadata = try XCTUnwrap(MapFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "8"]))
        let sources = metadata.requestNodes.map { node in
            var source = metadata.source(for: node.id) ?? SessionSource(id: node.id, title: node.title)
            source.isRunning = true
            return source
        }
        let snapshot = RoutingFlowSnapshot(sources: Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) }))
        for width: CGFloat in [640, 1200] {
            for dark in [false, true] {
                let renderer = ImageRenderer(content: MapConstellation(snapshot: snapshot, metadata: metadata, visible: false)
                    .frame(width: width, height: 600).environment(\.colorScheme, dark ? .dark : .light))
                let image = try XCTUnwrap(renderer.nsImage)
                XCTAssertEqual(image.size, CGSize(width: width, height: 600))
                if let directory = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
                    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory)
                        .appendingPathComponent("map-\(Int(width))-\(dark ? "dark" : "light").png"))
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

extension MapCommandLayerTests {
    func testRealDroneAttributionKeepsIdentityAndLeavesUnknownOnCore() throws {
        var first = try XCTUnwrap(MapFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "two-sessions"]))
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
            let fixture = try XCTUnwrap(MapFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": name]))
            XCTAssertEqual(fixture.drones.count, name == "drones3" || name == "two-sessions" ? 3 : 1)
        }
        for size in [CGSize(width: 640, height: 600), CGSize(width: 960, height: 600), CGSize(width: 1200, height: 800)] {
            for count in [1, 3, 8, 12] {
                let targets = (0..<count).map { SessionSource(id: "fixture-\($0)") }
                let geometry = MapGeometry(size: size, targets: targets, hops: [])
                var drones = targets.flatMap { target in (0..<7).map { Drone(id: target.id + "-\($0)", category: "nova", sessionID: target.id) } }
                drones.append(Drone(id: "unscoped", category: nil, sessionID: nil))
                let flights = drones.map { MapPlayback.Flight(drone: $0, started: 0) }
                let swarm = MapSwarmLayout(geometry: geometry, targets: targets, flights: flights)
                XCTAssertLessThanOrEqual(swarm.sprites.count, 16)
                XCTAssertEqual(swarm.sprites.count + swarm.badges.map(\.count).reduce(0, +), drones.count)
                for sprite in swarm.sprites {
                    for sample in 0...100 {
                        let t = Double(sample) / 100
                        let point = sprite.route.point(t)
                        let frame = CGRect(x: point.x - 10, y: point.y - 10, width: 20, height: 20)
                        XCTAssertTrue(CGRect(origin: .zero, size: size).contains(frame), "Flight left canvas: \(size), \(point)")
                        for node in [geometry.user, geometry.orchestrator] {
                            XCTAssertGreaterThanOrEqual(hypot(point.x - node.x, point.y - node.y), MapGeometry.keepOutRadius)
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
        var playback = MapPlayback()
        playback.setVisible(true, at: date)
        playback.sync(drones: [drone], hops: [], at: date)
        XCTAssertEqual(playback.activeFlights(at: 0).count, 1)
        playback.setVisible(false, at: date.addingTimeInterval(0.2))
        XCTAssertEqual(playback.time(at: date.addingTimeInterval(100)), 0.2, accuracy: 0.0001)
        playback.setVisible(true, at: date.addingTimeInterval(100))
        playback.sync(drones: [], hops: [], at: date.addingTimeInterval(100))
        let returning = try XCTUnwrap(playback.flights[drone.id])
        XCTAssertTrue(returning.returning)
        XCTAssertEqual(returning.launchProgress, MapPlayback.easeOutExpo(0.2 / 0.7), accuracy: 0.0001)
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
        let data = MapFixture.trafficTranscript()
        let hops = await reader.parseFixture(data + data)
        XCTAssertEqual(hops.count, 2)
        XCTAssertEqual(hops.filter { $0.kind == .incoming }.count, 1)
        XCTAssertEqual(hops.filter { $0.kind == .out }.count, 1)
        XCTAssertEqual(hops.first?.droneID, "fixture-nova")
        var playback = MapPlayback()
        playback.sync(drones: [], hops: hops, at: Date())
        playback.sync(drones: [], hops: hops, at: Date())
        XCTAssertEqual(playback.events.count, 2)
        let fixture = try XCTUnwrap(MapFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "traffic"]))
        let flow = await MapFixture.flow(fixture, environment: ["PULSAR_MAP_FIXTURE": "traffic"])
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
            try write(["sessionId": "local_" + id, "cliSessionId": id], "Library/Application Support/Claude/claude-code-sessions/a/o/local_\(id).json")
        }
        let stamp = ISO8601DateFormatter().string(from: Date())
        func line(_ id: String, to: String) throws -> Data {
            var data = try JSONSerialization.data(withJSONObject: ["uuid": id, "timestamp": stamp,
                "message": ["role": "assistant", "content": [["type": "tool_use", "id": id, "name": "SendMessage", "input": ["to": to]]]]])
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


extension MapCommandLayerTests {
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
            let fixture = try XCTUnwrap(MapFixture.snapshot(environment: environment))
            let flow = await MapFixture.flow(fixture, environment: environment)
            for width: CGFloat in [640, 1200] {
                let renderer = ImageRenderer(content: MapConstellation(snapshot: flow, metadata: fixture, visible: false)
                    .frame(width: width, height: 600))
                let image = try XCTUnwrap(renderer.nsImage)
                XCTAssertEqual(image.size, CGSize(width: width, height: 600))
                if let directory = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
                    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory)
                        .appendingPathComponent("map-\(name)-\(Int(width)).png"))
                }
            }
        }
    }
}


extension MapCommandLayerTests {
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

extension MapCommandLayerTests {
    func testTrafficUsesKnownSenderAndSharesPacketBudgetAndKeepOuts() throws {
        let targets = [SessionSource(id: "session")]
        let geometry = MapGeometry(size: CGSize(width: 640, height: 600), targets: targets, hops: [])
        let drone = Drone(id: "subagent:sender", category: "nova", sessionID: "session")
        let swarm = MapSwarmLayout(geometry: geometry, targets: targets, flights: [.init(drone: drone, started: 0)])
        let hops = (0..<20).map { index in
            RoutingHop(id: "message-\(index)", timestamp: Date(), kind: index % 2 == 0 ? .incoming : .out,
                       partyID: "session", summary: "", droneID: "sender")
        }
        let traffic = MapTrafficLayout(events: hops.map { .init(hop: $0, started: 1) }, geometry: geometry, targets: targets, swarm: swarm)
        let inbound = try XCTUnwrap(traffic.comets.first?.route)
        let sender = try XCTUnwrap(swarm.sprites.first)
        XCTAssertEqual(inbound.to, sender.position(at: 1, reduceMotion: false))
        XCTAssertEqual(traffic.comets[1].route?.to, geometry.points.first)
        XCTAssertEqual(traffic.comets.first?.card, geometry.cardFrames.first)
        XCTAssertEqual(traffic.activeCount(at: 1.5), 20)
        XCTAssertEqual(traffic.activeCount(at: 2.21), 0)
        let ambient = geometry.packets.prefix(max(0, MapGeometry.packetLimit - traffic.activeCount(at: 1.5))).count
        XCTAssertLessThanOrEqual(ambient + traffic.activeCount(at: 1.5), 24)
        for comet in traffic.comets {
            let route = try XCTUnwrap(comet.route)
            for sample in 0...400 {
                let point = route.point(Double(sample) / 400)
                for node in [geometry.user, geometry.orchestrator] {
                    XCTAssertGreaterThanOrEqual(hypot(point.x - node.x, point.y - node.y), MapGeometry.keepOutRadius)
                }
            }
        }
    }
}
