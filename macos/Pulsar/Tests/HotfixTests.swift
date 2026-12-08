import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import Pulsar

final class HotfixTests: XCTestCase {
    private var package: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent() }
    private var sources: URL { package.appendingPathComponent("Sources") }
    private func temporaryHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }
    private func write(_ raw: Any, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: raw).write(to: url, options: .atomic)
    }

    @MainActor
    func testNonUserLaunchNeverPresentsOrActivates() {
        final class Presenter: WindowPresenting {
            var preloads = 0
            var calls: [String] = []
            func preload() { preloads += 1 }
            func show(activate: Bool) { calls += ["orderFront", "makeKeyAndOrderFront"]; if activate { calls.append("activate") } }
        }
        for launch in [
            LaunchPresentation(cleanExit: false, firstLaunch: false, launchedByService: false, headless: false),
            LaunchPresentation(cleanExit: true, firstLaunch: false, launchedByService: true, headless: false),
            LaunchPresentation(cleanExit: true, firstLaunch: true, launchedByService: false, headless: true),
            LaunchPresentation(cleanExit: false, firstLaunch: true, launchedByService: true, headless: false)
        ] {
            let presenter = Presenter()
            launch.present(using: presenter)
            XCTAssertEqual(presenter.preloads, 1)
            XCTAssertTrue(presenter.calls.isEmpty)
        }
        for clean in [false, true] {
            let presenter = Presenter()
            LaunchPresentation(cleanExit: clean, firstLaunch: true, launchedByService: false, headless: false).present(using: presenter)
            XCTAssertEqual(presenter.calls, ["orderFront", "makeKeyAndOrderFront", "activate"])
        }
    }

    func testWindowPresentationCallSiteInventory() throws {
        let regex = try NSRegularExpression(pattern: #"\.(?:orderFront(?:Regardless)?|makeKeyAndOrderFront|activate)\s*\("#)
        var inventory: [String] = []
        for case let file as URL in FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)! where file.pathExtension == "swift" {
            let code = try String(contentsOf: file, encoding: .utf8)
            for (index, line) in code.components(separatedBy: "\n").enumerated() where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                if regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    inventory.append("\(file.lastPathComponent):\(index + 1) \(line.trimmingCharacters(in: .whitespaces))")
                    XCTAssertEqual(file.lastPathComponent, "LaunchPresentation.swift", "A new fronting call must go through the user-action presenter")
                }
            }
        }
        XCTAssertEqual(inventory.count, 3)
        let presentation = try String(contentsOf: sources.appendingPathComponent("App/LaunchPresentation.swift"), encoding: .utf8)
        XCTAssertTrue(presentation.contains("if isUserAction { presenter.show(activate: true) }"))
        // Explicit show/About actions, the opted-in hotkey HUD and the Missions in-app browser use the shared presenter.
        let callerMethods = ["CommandCentreView.swift": "show", "AppDelegate.swift": "showAbout", "VoiceInputHUDController.swift": "refresh",
                             // The in-app browser opens only from a click on a Missions link.
                             "MissionLinks.swift": "showWindow",
                             // The speaking card is on by setting and never activates Orbit.
                             "SpeakingCard.swift": "show"]
        let functions = try NSRegularExpression(pattern: #"\bfunc\s+(\w+)\s*\("#)
        for case let file as URL in FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)! where file.pathExtension == "swift" {
            let code = try String(contentsOf: file, encoding: .utf8)
            var remainder = code.startIndex..<code.endIndex
            while let call = code.range(of: "UserWindowPresentation.show(", range: remainder) {
                let prefix = String(code[..<call.lowerBound]) as NSString
                let method = functions.matches(in: prefix as String, range: NSRange(location: 0, length: prefix.length)).last
                    .map { prefix.substring(with: $0.range(at: 1)) }
                XCTAssertNotNil(callerMethods[file.lastPathComponent], file.lastPathComponent)
                XCTAssertEqual(method, callerMethods[file.lastPathComponent], file.lastPathComponent)
                remainder = call.upperBound..<code.endIndex
            }
        }
        print("WINDOW PRESENTATION INVENTORY:\n" + inventory.joined(separator: "\n"))
    }

    func testSourceSleepPolicyAndTerminalAssetGuard() throws {
        for case let file as URL in FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)! where file.pathExtension == "swift" {
            let code = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(SourcePolicy.violations(code, filename: file.lastPathComponent), [])
            XCTAssertNil(code.range(of: #"(?:systemName|Image|asset)\s*[:(]\s*"terminal(?:\.fill)?""#, options: .regularExpression), file.lastPathComponent)
        }
        for sleep in ["Task.sleep(nanoseconds: 1)", "Task.sleep(for: .seconds(1))", "Task<Never, Never>.sleep(nanoseconds: 1)"] {
            XCTAssertFalse(SourcePolicy.violations("struct Sample: View { var body: some View { Text(\"x\").task { try await \(sleep) } } }", filename: "Sample.swift").isEmpty)
        }
        XCTAssertFalse(SourcePolicy.violations("struct Sample: View { var body: some View { Text(\"x\").onAppear { Task { try await SafeSleep.sleep(.seconds(1)) } } } }", filename: "Sample.swift").isEmpty)
        XCTAssertTrue(SourcePolicy.violations("struct Sample: View { var body: some View { Text(\"x\").task(id: true) { do { try await SafeSleep.sleep(.seconds(1)) } catch { return } } } }", filename: "Sample.swift").isEmpty)
    }

    func testFabricatedCrashCaptureCopiesAndSummarizesExactlyOnce() async throws {
        let home = try temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        let reports = home.appendingPathComponent("Library/Logs/DiagnosticReports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        for name in ["Pulsar-fabricated-abort.ips", "Pulsar-fabricated-breakpoint.ips"] {
            try FileManager.default.copyItem(at: package.appendingPathComponent("Tests/Fixtures/" + name), to: reports.appendingPathComponent(name))
        }
        let capture = CrashCapture(home: home, fallbackCommit: "fixture-build")
        let records = try await capture.collect()
        XCTAssertEqual(records.count, 2)
        let abort = try XCTUnwrap(records.first { $0.signal == "SIGABRT" })
        XCTAssertEqual(abort.exception, "EXC_CRASH")
        XCTAssertEqual(abort.topPulsarFrame, "FixturePlayback.start()")
        XCTAssertEqual(abort.buildCommit, "abcdef012345")
        let trap = try XCTUnwrap(records.first { $0.exception == "EXC_BREAKPOINT" })
        XCTAssertEqual(trap.topPulsarFrame, "FixtureView.refresh()")
        XCTAssertEqual(trap.buildCommit, "fixture-build")
        let second = try await capture.collect()
        XCTAssertEqual(second, records)
        let folder = home.appendingPathComponent(".claude/pulsar/crashes")
        let lines = try String(contentsOf: folder.appendingPathComponent("summary.jsonl"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".ips") }.count, 2)
    }

    @MainActor
    func testTestSpeechHasNoQueueLogHistoryOrTranscriptEffects() async throws {
        let home = try temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        let old = ProcessInfo.processInfo.environment["PULSAR_AUTH_DIR"]
        setenv("PULSAR_AUTH_DIR", home.path, 1)
        defer { if let old { setenv("PULSAR_AUTH_DIR", old, 1) } else { unsetenv("PULSAR_AUTH_DIR") } }
        let queue = AudioQueueActor()
        let broadcaster = SSEBroadcaster()
        let response = try await PulsarHTTPServer.handleSpeakBody(["text": "Fabricated test line", "test": true], audioQueue: queue, sseBroadcaster: broadcaster)
        XCTAssertEqual(response.status.code, 200)
        let state = await queue.statusSnapshot()
        XCTAssertEqual(state.total, 0)
        XCTAssertTrue(state.recentHistory.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("speech.jsonl").path))
        XCTAssertTrue(PulsarHTTPServer.isTestSpeech([:], environment: ["PULSAR_TEST_SPEECH": "1"]))
        let playback = PlaybackState()
        let event = try JSONDecoder().decode(VoiceActiveEvent.self, from: Data(#"{"type":"speak","text":"Fabricated test line","test":true}"#.utf8))
        playback.updateFromVoiceActive(event)
        XCTAssertFalse(playback.isPlaying)
        XCTAssertTrue(playback.recentLines.isEmpty)
        let script = try String(contentsOf: package.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/say.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("--test)"))
        XCTAssertTrue(script.contains("PULSAR_TEST_SPEECH"))
        XCTAssertTrue(script.contains("test: $test"))
    }

    func testSayScriptTestFlagAndEnvironmentReachTheDaemonSilently() async throws {
        let home = try temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        let bin = home.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let curl = bin.appendingPathComponent("curl")
        let mock = """
        #!/bin/sh
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -d|--data) printf '%s' "$2" > "$PULSAR_SPEECH_CAPTURE"; exit 0 ;;
            esac
            shift
        done
        exit 0
        """
        try Data(mock.utf8).write(to: curl)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: curl.path)
        let token = home.appendingPathComponent("token")
        try Data("fixture-token".utf8).write(to: token)
        let capture = home.appendingPathComponent("request.json")
        let script = package.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/say.sh")
        for flag in [true, false] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [script.path] + (flag ? ["--test"] : []) + ["Fabricated probe line", "--session", "Fixture", "--session-ref", "fixture"]
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = bin.path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
            environment["PULSAR_TOKEN_FILE"] = token.path
            environment["PULSAR_SPEECH_CAPTURE"] = capture.path
            environment["PULSAR_TEST_SPEECH"] = flag ? "0" : "1"
            process.environment = environment
            let output = Pipe(); process.standardOutput = output
            try process.run(); process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertTrue(output.fileHandleForReading.readDataToEndOfFile().isEmpty)
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: capture)) as? [String: Any])
            XCTAssertEqual(raw["test"] as? Bool, true)
            let queue = AudioQueueActor()
            let response = try await PulsarHTTPServer.handleSpeakBody(raw, audioQueue: queue, sseBroadcaster: SSEBroadcaster())
            XCTAssertEqual(response.status.code, 200)
            let state = await queue.statusSnapshot()
            XCTAssertEqual(state.total, 0)
            XCTAssertTrue(state.recentHistory.isEmpty)
        }
    }

    func testSharedLiveSetIncludesSeatsRetiredTuckedAndCorrectSubagentParents() async throws {
        let home = try temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        let now = Date()
        try write(["chiefOfStaffSessionId": "local_seat", "commandCentreSessionId": "local_router", "retiredSessionIds": ["local_retired"]], to: home.appendingPathComponent(".claude/command-centre.json"))
        let desktop = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
        for id in ["seat", "retired", "tucked", "archived", "stale", "build"] {
            let raw: [String: Any] = ["sessionId": "local_" + id, "cliSessionId": "cli-" + id, "title": "Fixture " + id,
                "lastActivityAt": now.addingTimeInterval(id == "stale" ? -601 : -180).timeIntervalSince1970 * 1000,
                "isArchived": id == "archived", "isRunning": id == "seat"]
            try write(raw, to: desktop.appendingPathComponent("a/org/local_\(id).json"))
        }
        // A newer readable copy wins over an archived duplicate in another account.
        try write(["sessionId": "local_build", "cliSessionId": "cli-build", "title": "Stale duplicate", "isArchived": true, "lastActivityAt": 1], to: desktop.appendingPathComponent("b/org/local_build.json"))
        try write(["local_tucked": ["tucked": true]], to: home.appendingPathComponent("Library/Application Support/Pulsar/cleared.json"))
        for (parent, agent) in [("build", "one"), ("retired", "two"), ("seat", "three")] {
            let file = home.appendingPathComponent(".claude/projects/fixture/cli-\(parent)/subagents/agent-\(agent).jsonl")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var data = try JSONSerialization.data(withJSONObject: ["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: now),
                "message": ["content": [["type": "tool_use", "id": "fixture-call", "name": "Read", "input": ["file_path": "Sources/Example.swift"]]]]])
            data.append(10); try data.write(to: file)
        }
        let engine = LiveSessions(home: home)
        await engine.refresh(now: now)
        let snapshot = await engine.snapshot(now: now)
        XCTAssertEqual(snapshot.live.count, 7) // four sessions + three sub-agents
        XCTAssertEqual(snapshot.live.first { $0.id == "local_build" }?.title, "Fixture build")
        XCTAssertTrue(snapshot.live.contains { $0.id == "local_retired" && $0.isRetired })
        for (parent, agent) in [("build", "one"), ("retired", "two"), ("seat", "three")] {
            XCTAssertEqual(snapshot.live.first { $0.id.hasSuffix("agent-" + agent) }?.parentId, "local_" + parent)
        }
        let flow = snapshot.applying(to: RoutingFlowSnapshot(seat: SessionSource(id: "local_router"), team: SessionSource(id: "local_seat")))
        let topology = CommandCentreSessionTopology(snapshot: flow, metadata: AgentMapSnapshot(), now: now)
        let mapIDs = Set(topology.targets.map(\.id) + topology.children.values.flatMap { $0.map(\.id) })
        XCTAssertEqual(mapIDs.union(["local_seat"]), Set(snapshot.live.map(\.id)))
        XCTAssertEqual(topology.children["local_build"]?.map(\.id), ["local_build/agent-one"])
        XCTAssertEqual(topology.children["local_seat"]?.map(\.id), ["local_seat/agent-three"])
        let geometry = CommandCentreGeometry(size: CGSize(width: 1400, height: 1100), targets: topology.targets, hops: [], children: topology.children, orchestratorSeat: flow.team, routerSeat: flow.seat)
        XCTAssertEqual(Set(geometry.satellites.flatMap(\.sessionIDs)), Set(snapshot.live.filter { $0.parentId != nil }.map(\.id)))
        await engine.stop()
    }

    @MainActor
    func testLastFiftySpokenLinesLoadAndAppendLiveSpeech() async throws {
        let home = try temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        let log = home.appendingPathComponent("speech.jsonl")
        var data = Data()
        for index in 0..<65 {
            let raw: [String: Any] = ["text": "Fixture line \(index)", "resolved_category": "nova", "muted": index == 63, "test": index == 64]
            data.append(try JSONSerialization.data(withJSONObject: raw)); data.append(10)
        }
        try data.write(to: log)
        let playback = PlaybackState()
        await playback.loadSpokenHistory(from: log)
        XCTAssertEqual(playback.recentLines.count, 50)
        XCTAssertEqual(playback.recentLines.first?.text, "Fixture line 62")
        XCTAssertEqual(playback.recentLines.last?.text, "Fixture line 13")
        let event = try JSONDecoder().decode(VoiceActiveEvent.self, from: Data(#"{"id":"live","type":"speak","text":"Live fixture line","agent":"echo","duration":1}"#.utf8))
        playback.updateFromVoiceActive(event)
        XCTAssertEqual(playback.recentLines.first?.text, "Live fixture line")
        await playback.loadSpokenHistory(from: log)
        XCTAssertEqual(playback.recentLines.count, 50)
        XCTAssertEqual(playback.recentLines.first?.text, "Live fixture line")
    }

    @MainActor
    func testFaceSnapshotsAndProportionalKeylines() throws {
        for (size, expected) in [(16.0, 1.5), (24, 1.92), (30, 2.4), (48, 3.84), (96, 4)] {
            XCTAssertEqual(FaceGeometry(size: size).ringWidth, expected, accuracy: 0.001)
            let renderer = ImageRenderer(content: FaceView(category: "nova", size: size))
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.nsImage)
            // The coloured keyline sits on the picture: just inside it is the portrait, never a card-coloured gap.
            let bitmap = try XCTUnwrap(renderer.cgImage.map(NSBitmapImageRep.init(cgImage:)))
            let card = try XCTUnwrap(NSColor(DesignTokens.cardSurface).usingColorSpace(.sRGB))
            for x in [Int(ceil(expected * 2)) + 1, Int(ceil(expected * 2)) + 2] {
                let pixel = try XCTUnwrap(bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
                let distance = abs(pixel.redComponent - card.redComponent) + abs(pixel.greenComponent - card.greenComponent) + abs(pixel.blueComponent - card.blueComponent)
                XCTAssertGreaterThan(distance, 0.08, "Size \(size): a gap the colour of the card at x \(x)")
            }
            XCTAssertEqual(image.size, CGSize(width: size, height: size))
            let attachment = XCTAttachment(image: image); attachment.name = "face-\(Int(size))"; attachment.lifetime = .keepAlways; add(attachment)
        }
        let assigned = DroneRegistry.assignedCategory(id: "fixture-session")
        XCTAssertEqual(assigned, DroneRegistry.assignedCategory(id: "fixture-session"))
        XCTAssertNotEqual(assigned, "pulsar")
        for drone in DroneRegistry.drones where drone.category != "pulsar" {
            if let type = drone.agentTypes.first {
                XCTAssertEqual(DroneRegistry.assignedCategory(id: "fixture", type: type), drone.category)
            }
        }
    }

    func testAudioClockGateStartsOnProgressAndFallsBackAfter300Milliseconds() {
        var gate = AudioPresentationGate(scheduledAt: 10)
        XCTAssertNil(gate.update(now: 10.1, audioElapsed: 0))
        XCTAssertEqual(gate.update(now: 10.205, audioElapsed: 0.005), .started(at: 10.2))
        XCTAssertNil(gate.update(now: 10.21, audioElapsed: 0.01))
        var failed = AudioPresentationGate(scheduledAt: 10)
        XCTAssertNil(failed.update(now: 10.299, audioElapsed: 0))
        XCTAssertEqual(failed.update(now: 10.301, audioElapsed: 0), .fallback)
        XCTAssertNil(failed.update(now: 10.4, audioElapsed: 0))
        XCTAssertEqual(failed.update(now: 10.505, audioElapsed: 0.005), .clock(at: 10.5))
    }

    @MainActor
    func testSilentAudioClockToTextStartGap() async throws {
        let home = try temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        let url = home.appendingPathComponent("silence.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 22_050))
        buffer.frameLength = 22_050
        // An all-zero PCM fixture exercises the real player without audible test speech.
        buffer.floatChannelData?[0].initialize(repeating: 0, count: Int(buffer.frameLength))
        do { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: buffer) }
        let player = try ClockedAudioPlayer(url: url)
        defer { player.stop() }
        guard player.start() else { throw XCTSkip("Audio device unavailable") }
        let playback = PlaybackState()
        var gate = AudioPresentationGate(scheduledAt: Date().timeIntervalSince1970)
        for _ in 0..<100 {
            let now = Date().timeIntervalSince1970
            let elapsed = player.elapsed
            if case let .started(start) = gate.update(now: now, audioElapsed: elapsed) {
                let raw: [String: Any] = ["id": "silent-clock-fixture", "type": "speak", "text": "Silent timing fixture", "duration": 0.5, "offset": elapsed, "audio_started_at": start]
                let event = try JSONDecoder().decode(VoiceActiveEvent.self, from: JSONSerialization.data(withJSONObject: raw))
                playback.updateFromVoiceActive(event)
                let gap = (Date().timeIntervalSince1970 - start) * 1000
                print(String(format: "PLAYER CLOCK → TEXT STATE START GAP: %.2f ms (real AVAudioPlayer currentTime; silent PCM)", gap))
                XCTAssertLessThan(gap, 50)
                XCTAssertFalse(playback.revealedText.isEmpty)
                return
            }
            try await SafeSleep.sleep(.milliseconds(5))
        }
        throw XCTSkip("Audio clock did not progress on this test host")
    }
    func testPlainTitlesRemoveWholeEmojiPrefixes() {
        for title in ["🚀 Build project", "👩🏽‍💻 Build project", "🇦🇺 Build project", "🛠️ Build project", "☀︎ Build project", "🚀 · 👩‍👩‍👧‍👦 — Build project", "1️⃣ Build project"] {
            XCTAssertEqual(SessionTitle.plain(title), "Build project", title)
        }
        XCTAssertEqual(SessionTitle.plain("Build 123 — version 2"), "Build 123 — version 2")
        XCTAssertEqual(SessionTitle.plain("  Build project  "), "Build project")
        XCTAssertEqual(SessionTitle.plain("🇳🇿"), "")
    }

    func testEveryPortraitUsesTheSharedAvatarShape() throws {
        for name in ["Views/Shared/FaceView.swift", "Views/Shared/PortraitView.swift", "CommandCentre/Components.swift"] {
            let code = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            let faceCode = name.hasSuffix("Components.swift") ? String(code[code.range(of: "struct UserAvatar")!.lowerBound...]) : code
            XCTAssertTrue(faceCode.contains("AvatarShape"), name)
            XCTAssertNil(faceCode.range(of: #"\bCircle\s*\("#, options: .regularExpression), name)
        }
        let bar = try String(contentsOf: sources.appendingPathComponent("CommandCentre/AgentBar.swift"), encoding: .utf8)
        XCTAssertFalse(bar.contains("recentLines.reversed()"))
        XCTAssertFalse(bar.contains("Button(\"Latest\")"))
        XCTAssertTrue(bar.contains(".move(edge: .top)"))
        XCTAssertTrue(bar.contains("? 24 : 32"))
        XCTAssertFalse(bar.contains("rows(collapsed: collapsedSessions)"), "user rule 7 Dec: Agents module shows only the transcript")
        XCTAssertTrue(bar.contains(".task { await viewModel.playback.loadSpokenHistory() }"))
    }

    func testTwoSessionsKeepTheirOwnCastChildrenAndCollapseTogether() async throws {
        let home = try temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        let now = Date()
        for (index, category) in ["iris", "nova"].enumerated() {
            let id = "local_owner-\(index)", cli = "cli-\(index)"
            try write(["sessionId": id, "cliSessionId": cli, "title": "🚀 Work \(index)", "isRunning": true,
                       "lastActivityAt": now.addingTimeInterval(Double(index)).timeIntervalSince1970 * 1000],
                      to: home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/org/\(id).json"))
            for child in 0..<2 {
                let raw: [String: Any] = ["type": "assistant", "agent": category,
                    "timestamp": ISO8601DateFormatter().string(from: now),
                    "message": ["role": "assistant", "content": [["type": "text", "text": "Checking work"]]]]
                let url = home.appendingPathComponent(".claude/projects/project/\(cli)/subagents/agent-\(child).jsonl")
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                var data = try JSONSerialization.data(withJSONObject: raw); data.append(10); try data.write(to: url)
            }
        }
        let engine = LiveSessions(home: home)
        await engine.refresh(now: now)
        let snapshot = await engine.snapshot(now: now)
        let rows = snapshot.rows
        XCTAssertEqual(rows.count, 6)
        for start in [0, 3] {
            let owner = rows[start]
            XCTAssertNil(owner.parentId)
            XCTAssertEqual(rows[start + 1].parentId, owner.id)
            XCTAssertEqual(rows[start + 2].parentId, owner.id)
            XCTAssertEqual(snapshot.depth(of: rows[start + 1]), 1)
            XCTAssertEqual(snapshot.rows(collapsed: [owner.id]).count, 4)
            XCTAssertEqual(snapshot.rows(collapsed: [owner.id]).filter { $0.parentId == owner.id }.count, 0)
            for child in rows[(start + 1)...(start + 2)] {
                XCTAssertTrue(LiveMapGraph.title(child).hasPrefix(DroneRegistry.speaker(for: child.castCategory).name + " · "), "Role, then task title")
                XCTAssertNotEqual(child.displayTitle.lowercased(), "sub-agent")
            }
        }
        await engine.stop()
    }

    func testLiveListSortsWaitingWorkingThenIdleWithChildrenAttached() {
        let now = Date()
        func row(_ id: String, _ state: LiveSession.State, age: Double) -> LiveSession {
            LiveSession(id: id, title: id, state: state, startedAt: now, lastActivityAt: now.addingTimeInterval(-age), live: true)
        }
        // Waiting means something open to answer (8 Dec 2026); a quiet row with nothing open leaves.
        var wait = row("wait", .waiting_on_user, age: 100); wait.permissionRequested = true
        let snapshot = LiveSessionsSnapshot(sessions: [row("idle", .idle, age: 1), row("old-work", .tool, age: 50), wait, row("new-work", .thinking, age: 2)])
        XCTAssertEqual(snapshot.rows.map(\.id), ["wait", "new-work", "old-work", "idle"])
        XCTAssertEqual(snapshot.rows[1].updatedLabel(now: now.addingTimeInterval(120)), "updated 2m ago")
    }

    func testAreaHostsAndScheduledContinuationsHiddenButLiveOrchestratorListed() async throws {
        let home = try temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        let app = home.appendingPathComponent("Library/Application Support/Claude")
        try write(["chiefOfStaffSessionId": "local_orchestrator"], to: home.appendingPathComponent(".claude/command-centre.json"))
        try write(["preferences": ["epitaxyPrefs": ["dframe-group-scopes": ["account/org": [
            "groups": [["id": "area", "name": "Any name", "mode": "code"]],
            "assignments": ["code:local_work": "area", "code:local_container": "area"]]]]]],
            to: app.appendingPathComponent("claude_desktop_config.json"))
        for id in ["container", "flagged", "work", "orchestrator", "scheduled", "continued"] {
            var record: [String: Any] = ["sessionId": "local_" + id, "title": "Same title", "isRunning": true,
                                               "lastActivityAt": Date().timeIntervalSince1970 * 1000]
            if id == "work" { record["spawnedFrom"] = ["sessionId": "local_container"]; record["startChain"] = ["firstSessionId": "local_container"] }
            if id == "flagged" { record["isAreaHost"] = true }
            if id == "scheduled" { record["scheduledTaskId"] = "routine" }
            if id == "continued" { record["scheduledRunContinued"] = true }
            try write(record, to: app.appendingPathComponent("claude-code-sessions/account/org/local_\(id).json"))
        }
        let engine = LiveSessions(home: home)
        await engine.refresh()
        let snapshot = await engine.snapshot()
        XCTAssertEqual(Set(snapshot.rows.map(\.id)), ["local_work", "local_orchestrator"])
        XCTAssertEqual(snapshot.live.first { $0.id == "local_orchestrator" }?.droneCategory, "pulsar")
        XCTAssertEqual(snapshot.depth(of: try XCTUnwrap(snapshot.rows.first { $0.id == "local_work" })), 0)
        await engine.stop()
    }

    func testVoiceSettingsDefaultPersistenceAndGateCounts() throws {
        let home = try temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        let old = ProcessInfo.processInfo.environment["PULSAR_STORAGE"]
        setenv("PULSAR_STORAGE", home.path, 1)
        let config = PulsarConfig.shared; config.reload()
        defer {
            if let old { setenv("PULSAR_STORAGE", old, 1) } else { unsetenv("PULSAR_STORAGE") }
            config.reload()
        }
        XCTAssertEqual(config.voiceScope, .all)
        for ref in [nil, "ordinary-session", "local_router", "local_orchestrator"] {
            XCTAssertTrue(VoiceScope.all.allows(sessionRef: ref, orchestratorRef: "orchestrator"))
            XCTAssertFalse(VoiceScope.mute.allows(sessionRef: ref, orchestratorRef: "orchestrator"))
        }
        XCTAssertTrue(VoiceScope.orchestrator.allows(sessionRef: "local_orchestrator", orchestratorRef: "orchestrator"))
        XCTAssertFalse(VoiceScope.orchestrator.allows(sessionRef: "ordinary-session", orchestratorRef: "orchestrator"))
        XCTAssertFalse(VoiceScope.orchestrator.allows(sessionRef: nil, orchestratorRef: nil))
        let before = DaemonAuth.speechDrops
        XCTAssertNil(DaemonAuth.speechDropSource(sessionRef: "ordinary-session", source: "fixture", scope: .all))
        XCTAssertEqual(DaemonAuth.speechDrops, before)
        XCTAssertEqual(DaemonAuth.speechDropSource(sessionRef: "ordinary-session", source: "fixture", scope: .mute), "fixture")
        XCTAssertEqual(DaemonAuth.speechDrops["fixture"], (before["fixture"] ?? 0) + 1)
        for scope in VoiceScope.allCases {
            try config.set("PULSAR_VOICES", value: scope.rawValue)
            config.reload()
            XCTAssertEqual(config.voiceScope, scope)
        }
    }

    @MainActor
    func testTranscriptLiveEventsMergeWithTailAndUseRecordedTimes() async throws {
        let home = try temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        let url = home.appendingPathComponent("speech.jsonl")
        let playback = PlaybackState()
        let first = #"{"id":"one","ts":"2026-11-30T23:59:00Z","text":"First line","resolved_category":"iris"}"#
        try Data((first + "\n").utf8).write(to: url)
        await playback.loadSpokenHistory(from: url)
        for _ in 0..<2 {
            let event = try JSONDecoder().decode(VoiceActiveEvent.self, from: Data(#"{"id":"two","ts":"2026-12-01T00:01:00Z","type":"speak","text":"New line","agent":"nova","duration":1}"#.utf8))
            playback.updateFromVoiceActive(event)
        }
        XCTAssertEqual(playback.recentLines.map(\.text), ["New line", "First line"])
        let second = #"{"id":"two","ts":"2026-12-01T00:01:00Z","text":"New line","resolved_category":"nova"}"#
        let third = #"{"id":"three","ts":"2026-12-01T00:02:00Z","text":"While hidden","resolved_category":"echo"}"#
        try Data(([first, second, third].joined(separator: "\n") + "\n").utf8).write(to: url)
        playback.recentLines[0].timestamp = .distantPast
        await playback.loadSpokenHistory(from: url)
        XCTAssertEqual(playback.recentLines.map(\.text), ["While hidden", "New line", "First line"])
        XCTAssertEqual(playback.recentLines[1].timestamp, SpokenHistory.timestamp("2026-12-01T00:01:00Z"))
        let time = SpokenHistory.timestamp("2026-12-01T00:02:00Z")
        XCTAssertEqual(playback.recentLines.first?.timestamp, time)
        XCTAssertEqual(SpokenHistory.timeLabel(time, now: time.addingTimeInterval(59)), "now")
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm"
        XCTAssertEqual(SpokenHistory.timeLabel(time, now: time.addingTimeInterval(60)), formatter.string(from: time))
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        XCTAssertTrue(SpokenHistory.startsDay(playback.recentLines[2].timestamp, after: playback.recentLines[1].timestamp, calendar: calendar))
        XCTAssertFalse(SpokenHistory.startsDay(playback.recentLines[1].timestamp, after: playback.recentLines[0].timestamp, calendar: calendar))
        let clock = try JSONDecoder().decode(VoiceActiveEvent.self, from: Data(#"{"id":"two","type":"clock","ts":"2026-12-01T00:01:01Z","offset":0.01}"#.utf8))
        playback.updateFromVoiceActive(clock)
        XCTAssertEqual(playback.recentLines[1].timestamp, SpokenHistory.timestamp("2026-12-01T00:01:01Z"))
    }

    func testAgentBarUsesSharedOverlayAndHasNoLatestJumpPill() throws {
        let code = try String(contentsOf: sources.appendingPathComponent("CommandCentre/AgentBar.swift"), encoding: .utf8)
        XCTAssertFalse(code.contains("Latest"), "The jump pill must stay removed")
        XCTAssertFalse(code.contains("New lines above"), "Newest lines are at the top, so a pill pointing up only covers a line")
        XCTAssertNil(code.range(of: #"\bScrollView\s*\{"#, options: .regularExpression), "Every agent-bar scroll view uses the shared overlay")
        XCTAssertEqual(code.components(separatedBy: "OverlayScrollView {").count - 1, 1, "Only the transcript scrolls (user rule 7 Dec: Agents module shows only the transcript); the speaking head never scrolls")
        XCTAssertTrue(code.contains("recentLines.enumerated()"))
        XCTAssertFalse(code.contains("recentLines.reversed()"))
        let overlay = try String(contentsOf: sources.appendingPathComponent("CommandCentre/OverlayScrollView.swift"), encoding: .utf8)
        XCTAssertTrue(overlay.contains(".scrollIndicators(.never)"), "Never: hidden bars still take width when a mouse is attached")
        XCTAssertTrue(overlay.contains("accessibilityReduceMotion"))
        XCTAssertTrue(overlay.contains(".increased ? DesignTokens.textPrimary"))
    }

    @MainActor
    func testOverlayThumbTracksScrollDragResizeAndHasNoGutter() async throws {
        _ = NSApplication.shared
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                                         styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: OverlayScrollView {
            Color.clear.frame(height: 1200)
        }.frame(width: 300, height: 200))
        window.contentView = host
        defer { window.orderOut(nil); window.contentView = nil }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        for _ in 0..<50 {
            host.layoutSubtreeIfNeeded()
            if descendants(host).compactMap({ $0 as? OverlayScrollProbe.Probe }).first?.state.scrollView != nil { break }
            try await SafeSleep.sleep(.milliseconds(10))
        }
        let native = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }.first)
        let state = try XCTUnwrap(descendants(host).compactMap { $0 as? OverlayScrollProbe.Probe }.first?.state)
        XCTAssertTrue(state.scrollView === native, "The shared component must bind its own native scroll view")
        XCTAssertFalse(native.hasVerticalScroller)
        XCTAssertEqual(native.contentView.frame.width, 300, accuracy: 1, "System Always-show preference must not reserve width")
        XCTAssertFalse(state.visible)
        let top = state.thumb(in: 200)
        XCTAssertEqual(top.width, 4)
        XCTAssertEqual(top.minY, 2)
        XCTAssertGreaterThan(top.height, 24)
        state.hovering = true
        XCTAssertTrue(state.visible)
        XCTAssertEqual(state.thumb(in: 200).width, 6)
        state.hovering = false
        state.drag(translation: 80, height: 200)
        XCTAssertGreaterThan(state.fraction, 0)
        XCTAssertTrue(state.dragging)
        state.drag(translation: 10_000, height: 200)
        XCTAssertEqual(state.fraction, 1, accuracy: 0.001)
        XCTAssertEqual(state.thumb(in: 200).maxY, 198, accuracy: 0.1)
        XCTAssertEqual(state.thumb(in: 100).maxY, 98, accuracy: 0.1)
        state.endDrag()
        XCTAssertFalse(state.dragging)
        XCTAssertTrue(state.visible)
        try await SafeSleep.sleep(.milliseconds(900))
        XCTAssertFalse(state.visible, "Thumb hides at rest")
        state.scroll(to: -1)
        XCTAssertEqual(state.fraction, 0)
    }

    @MainActor
    func testSpeechEventAppearsAtTopWhileAgentBarStaysMounted() async throws {
        _ = NSApplication.shared
        let home = try temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        let history = home.appendingPathComponent("speech.jsonl")
        try Data(#"{"id":"old","ts":"2026-12-01T00:00:00Z","text":"Older mounted fixture","resolved_category":"iris"}"#.utf8).write(to: history)
        // Enable SwiftUI's accessibility tree inside this test process.
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previousAccessibility = NSApplication.shared.accessibilityAttributeValue(enhanced)
        NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApplication.shared.accessibilitySetValue(previousAccessibility, forAttribute: enhanced) }
        let model = DashboardViewModel()
        model.playback = PlaybackState(spokenHistoryURL: history)
        let sessions = LiveSessionStore()
        let suite = "Pulsar.AgentBarTests." + UUID().uuidString
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "agentBar.expanded")
        var mounts = 0
        var unmounts = 0
        let host = NSHostingView(rootView: AgentBar(viewModel: model, sessions: sessions)
            .defaultAppStorage(defaults)
            .onAppear { mounts += 1 }.onDisappear { unmounts += 1 }
            .frame(width: 304, height: 900))
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 304, height: 900),
                                         styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        // SwiftUI nodes expose the public Objective-C accessibility methods
        // without declaring conformance to AppKit's full accessibility protocol.
        func elements(_ object: AnyObject, depth: Int = 0) -> [AnyObject] {
            guard depth < 30 else { return [] }
            let children = object.accessibilityChildren?() ?? []
            return [object] + children.flatMap { elements($0 as AnyObject, depth: depth + 1) }
        }
        func value(_ element: AnyObject) -> String? {
            let selector = NSSelectorFromString("accessibilityValue")
            guard let object = element as? NSObject, object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue() as? String
        }
        func frame(_ label: String) -> CGRect? {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let tree = (host.accessibilityChildren() ?? []).flatMap { elements($0 as AnyObject) }
            return tree.first {
                $0.accessibilityLabel?() == label || value($0) == label
            }?.accessibilityFrame?()
        }
        for _ in 0..<100 {
            if frame("Older mounted fixture") != nil { break }
            try await SafeSleep.sleep(.milliseconds(10))
        }
        XCTAssertNotNil(frame("Older mounted fixture"), "Seed line must actually render before the event")
        let oldFrame = try XCTUnwrap(frame("Older mounted fixture"))
        let event = try JSONDecoder().decode(VoiceActiveEvent.self, from: Data(#"{"id":"new","ts":"2026-12-01T00:01:00Z","type":"speak","text":"Newest mounted fixture","agent":"nova","duration":1,"offset":1}"#.utf8))
        model.playback.updateFromVoiceActive(event)
        defer { model.playback.updateFromVoiceActive(try! JSONDecoder().decode(VoiceActiveEvent.self, from: Data(#"{"type":"idle"}"#.utf8))) }
        for _ in 0..<100 {
            if frame("Newest mounted fixture") != nil { break }
            try await SafeSleep.sleep(.milliseconds(10))
        }
        let newest = try XCTUnwrap(frame("Newest mounted fixture"), "Live speech must render without remounting")
        let older = try XCTUnwrap(frame("Older mounted fixture"))
        XCTAssertGreaterThan(newest.midY, older.midY, "Screen coordinates: newest line is above older line")
        XCTAssertLessThan(older.midY, oldFrame.midY, "The new line pushes the old one down")
        XCTAssertEqual(model.playback.recentLines.map(\.id), ["new", "old"])
        XCTAssertEqual(mounts, 1)
        XCTAssertEqual(unmounts, 0)
        XCTAssertTrue(window.contentView === host)
        XCTAssertFalse(window.isOnAnyScreen)
    }

}
