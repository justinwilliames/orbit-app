import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor final class PolishLaneTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 10000)
    private func row(_ category: String = "nova", age: Double = 0, status: String = "Editing settings.swift") -> LiveSession {
        LiveSession(id: "fixture/agent-one", parentId: "fixture", title: "Fixture mission", droneCategory: category,
            status: status, startedAt: now.addingTimeInterval(-300), lastActivityAt: now.addingTimeInterval(-age))
    }
    private func event(_ category: String?, id: String = "line", actual: Bool = true, type: String = "speak") throws -> VoiceActiveEvent {
        var raw: [String: Any] = ["id": id, "type": type, "text": "Editing settings.swift", "voice": "Default", "duration": 4]
        raw["agent"] = category
        if actual { raw["audio_started_at"] = Date().timeIntervalSince1970 }
        return try JSONDecoder().decode(VoiceActiveEvent.self, from: JSONSerialization.data(withJSONObject: raw))
    }
    func testEveryCastMemberHasExactlyOneFixedHomeAndSwapsOnRealPlayback() throws {
        let homes = CastStageState.homes
        XCTAssertEqual(Set(homes.keys), Set(DroneRegistry.categories))
        XCTAssertEqual(Set(homes.values).count, DroneRegistry.drones.count)
        let playback = PlaybackState()
        playback.updateFromVoiceActive(try event("nova", actual: false))
        XCTAssertEqual(playback.stage.category, "pulsar", "Presentation fallback is not playback")
        playback.updateFromVoiceActive(try event("nova", type: "clock"))
        XCTAssertEqual(playback.stage.category, "nova")
        playback.updateFromVoiceActive(try event("sentinel", id: "line2"))
        XCTAssertEqual(playback.stage.category, "sentinel")
        XCTAssertEqual(homes, CastStageState.homes, "Outgoing speaker returns to its original home")
        playback.updateFromVoiceActive(try event(nil, actual: false, type: "idle"))
        XCTAssertEqual(playback.stage.category, "sentinel")
        let idle = try XCTUnwrap(playback.stage.idleSince)
        playback.stage.tick(at: idle.addingTimeInterval(599))
        XCTAssertEqual(playback.stage.category, "sentinel")
        playback.stage.tick(at: idle.addingTimeInterval(600))
        XCTAssertEqual(playback.stage.category, "pulsar")
    }
    func testStaleClockAndMutedTestEventsCannotStealStage() throws {
        let playback = PlaybackState()
        playback.updateFromVoiceActive(try event("nova"))
        playback.updateFromVoiceActive(try event("atlas", id: "stale", type: "clock"))
        XCTAssertEqual(playback.stage.category, "nova")
        var muted = try event("atlas"); muted.muted = true
        playback.updateFromVoiceActive(muted)
        XCTAssertEqual(playback.stage.category, "nova")
    }
    func testPortMatchesA938a2fScriptedPresenceQueueAndSpeakerSequence() {
        func queued(_ id: String, _ category: String?, playing: Bool = false) -> QueueItem {
            QueueItem(id: id, position: 0, status: playing ? "playing" : "queued", voice: "Default", text: "Fixture", channel: nil,
                priority: false, agent: category, session: nil)
        }
        // Golden outputs transcribed from a938a2f's hasInFlightDrones, pulsarIsPresent,
        // activeSpeaker, participants and dedupedQueuedItems (speaker-only participant revision).
        let queue = [queued("1", "nova"), queued("2", "nova"), queued("3", "sentinel"), queued("4", nil)]
        let stream: [([String: String], Bool, String?, String?, [String], [String], String?)] = [
            ([:], false, nil, nil, [], ["nova", "sentinel", "pulsar"], nil),
            (["a": "nova", "b": "nova"], false, nil, nil, ["nova", "pulsar"], [], nil),
            (["a": "nova"], true, "Default", "sentinel", ["nova", "pulsar"], [], "sentinel"),
            ([:], true, "Default", "nova", ["pulsar"], ["sentinel", "pulsar"], "nova"),
            ([:], false, "Default", "nova", [], ["sentinel", "pulsar"], "nova"),
            ([:], false, nil, "nova", [], ["nova", "sentinel", "pulsar"], nil)
        ]
        for (flight, playing, voice, category, present, pending, speaker) in stream {
            let state = CastPresence(inFlight: flight, playing: playing, currentVoice: voice, category: category, queue: queue)
            XCTAssertEqual(state.present, present); XCTAssertEqual(state.queued, pending); XCTAssertEqual(state.speaker, speaker)
        }
    }
    func testPersonaOffIdentityOnMapMissionsTranscriptPopoverAndBar() throws {
        let saved = AgentPresentation.shared.personasEnabled
        defer { AgentPresentation.shared.personasEnabled = saved }
        AgentPresentation.shared.personasEnabled = false
        let scene = LiveMapScene(rows: [row()])
        XCTAssertEqual(scene.nodes.first { $0.id == LiveMapGraph.centreID }?.title, "Orchestrator")
        XCTAssertEqual(scene.nodes.first { $0.id == row().id }?.title, "Software Engineer · Fixture mission")
        let rolesSignature = scene.signature
        AgentPresentation.shared.personasEnabled = true
        XCTAssertNotEqual(LiveMapScene.signature([row()], missions: .init()), rolesSignature)
        AgentPresentation.shared.personasEnabled = false
        let expected = Set(["Orchestrator", "Product Manager", "Data & Analytics", "QA & Security", "Software Engineer", "Product Designer", "Product Marketing & Docs", "Growth & Lifecycle", "General Counsel", "Platform & SRE"])
        XCTAssertEqual(Set(DroneRegistry.drones.map(\.name)), expected)
        for drone in DroneRegistry.drones {
            if drone.category == "pulsar" { XCTAssertFalse(LiveMapGraph.title(row(drone.category)).hasPrefix(drone.role), "No worker is the Orchestrator") }
            else { XCTAssertEqual(LiveMapGraph.title(row(drone.category)), drone.role + " · Fixture mission", "Missions and live rows") }
            let source = SessionSource(id: "fixture/agent-one", title: "Fixture", droneCategory: drone.category)
            XCTAssertEqual(source.label, drone.role, "Map")
            XCTAssertEqual(DroneRegistry.speaker(for: drone.category).name, drone.role, "Bar, transcript and popover")
            XCTAssertNotNil(NSImage(systemSymbolName: drone.symbol, accessibilityDescription: nil))
            XCTAssertEqual(KokoroVoiceClient.resolvedVoice(forAgent: drone.category, override: drone.kokoroVoice, personasEnabled: false), KokoroVoiceClient.pulsarVoice)
            let prompt = DroneRegistry.personalityPrompt(for: drone.category)
            XCTAssertTrue(prompt.contains("No personas, jokes or catchphrases"))
            XCTAssertFalse(prompt.contains(drone.personality?.bio ?? "impossible"))
        }
    }
    func testTemplateUsesOnlyFixtureFeedAndNoModelByDefault() async throws {
        let sink = Lines()
        let tap = TapToTalkController(generate: { _, _ in XCTFail("Model is off"); return nil }, enqueue: { await sink.append($0, $1) })
        let snapshot = LiveSessionsSnapshot(sessions: [row()])
        let line = await tap.tap(category: "nova", snapshot: snapshot, previous: [], now: now, personas: false, modelEnabled: false)
        XCTAssertEqual(line, "Latest update: Editing settings.swift")
        XCTAssertEqual(tap.reactions["nova"], 1)
        let repeatLine = await tap.tap(category: "nova", snapshot: snapshot, previous: [], now: now.addingTimeInterval(9), modelEnabled: false)
        XCTAssertNil(repeatLine)
        XCTAssertEqual(tap.reactions["nova"], 1)
        let queued = await sink.values
        XCTAssertEqual(queued, ["Latest update: Editing settings.swift"])
    }
    func testTapEnqueuesBehindPlayingLineAndRejectsInventedFacts() async {
        let sink = Lines(["Already playing"])
        let tap = TapToTalkController(generate: { _, _ in "Shipped 999 fixes for ImaginaryProject" }, enqueue: { await sink.append($0, $1) })
        let snapshot = LiveSessionsSnapshot(sessions: [row()])
        let line = await tap.tap(category: "nova", snapshot: snapshot, previous: [], now: now, personas: false, modelEnabled: true)
        XCTAssertEqual(line, "Latest update: Editing settings.swift")
        let queued = await sink.values
        XCTAssertEqual(queued, ["Already playing", "Latest update: Editing settings.swift"])
        let context = CastWorkContext.recent(category: "nova", snapshot: snapshot, previous: [], now: now)
        XCTAssertFalse(LineFactCheck.accepts("Editing settings.swift fixed 123", context: context))
        XCTAssertTrue(LineFactCheck.accepts("I am Editing settings.swift", context: context))
    }
    func testRecentFeedFiltersOtherAgentsOldAndPrivateWorkAndAvoidsRepeats() {
        var excluded = row(status: "Secret status"); excluded.isExcluded = true
        let snapshot = LiveSessionsSnapshot(sessions: [row(age: 7201, status: "Old"), row("atlas"), excluded, row()],
            castWork: [.init(category: "nova", sessionID: "fixture/agent-one", sentence: "Checking layout", timestamp: now.addingTimeInterval(-5))])
        let context = CastWorkContext.recent(category: "nova", snapshot: snapshot,
            previous: [.init(category: "nova", text: "Latest update: Editing settings.swift")], now: now)
        XCTAssertEqual(context.facts, ["Editing settings.swift", "Checking layout"])
        XCTAssertEqual(TapToTalkController.template(context: context, personas: false), "Latest update: Checking layout")
    }
    func testIdleTemplateAndMissingModelFallback() async {
        let tap = TapToTalkController(generate: { _, _ in nil }, enqueue: { _, _ in })
        let idle = await tap.tap(category: "nova", snapshot: .init(), previous: [], now: now, personas: false, modelEnabled: false)
        XCTAssertEqual(idle, "No recent work to report.")
        let fallback = await tap.tap(category: "nova", snapshot: .init(sessions: [row()]), previous: [], now: now.addingTimeInterval(10), personas: false, modelEnabled: true)
        XCTAssertEqual(fallback, "Latest update: Editing settings.swift")
    }
    func testFourSecondModelDeadlineFallsBack() async {
        let tap = TapToTalkController(generate: { _, _ in
            try? await SafeSleep.sleep(.seconds(5))
            return "I am Editing settings.swift"
        }, enqueue: { _, _ in })
        let start = Date()
        let line = await tap.tap(category: "nova", snapshot: .init(sessions: [row()]), previous: [], now: now, personas: false, modelEnabled: true)
        XCTAssertLessThan(Date().timeIntervalSince(start), 4.5)
        XCTAssertEqual(line, "Latest update: Editing settings.swift")
    }
    func testNeutralSpeechAndSettingsContract() throws {
        let settings = try JSONDecoder().decode(DaemonSettings.self, from: Data(#"{"personas_enabled":false,"generate_lines":true}"#.utf8))
        XCTAssertEqual(settings.personasEnabled, false)
        XCTAssertEqual(settings.generateLines, true)
        let savedPersonas = AgentPresentation.shared.personasEnabled
        let savedGenerate = AgentPresentation.shared.generateLines
        defer {
            AgentPresentation.shared.personasEnabled = savedPersonas
            AgentPresentation.shared.generateLines = savedGenerate
        }
        let vm = DashboardViewModel()
        vm.applySSEUpdate([.settings(settings)])
        XCTAssertFalse(AgentPresentation.shared.personasEnabled)
        XCTAssertTrue(AgentPresentation.shared.generateLines)
        vm.applySSEUpdate([.settings(settings)])
        XCTAssertEqual(vm.settings, settings)
        let context = CastWorkContext.recent(category: "nova", snapshot: .init(sessions: [row()]), previous: [], now: now)
        XCTAssertEqual(AgentPresentation.neutralSpeech(category: "nova", context: context), "Software Engineer: Editing settings.swift")
    }

    func testOnboardingNumberingRequiredVoiceAndCannotSkipConnection() {
        XCTAssertEqual(OnboardingStep.allCases.map { $0.rawValue + 1 }, Array(1...9))
        XCTAssertFalse(OnboardingStep.voice.optional)
        let defaults = TestDefaults.suite("PolishLaneTests.\(UUID().uuidString)")!
        let model = OnboardingModel(defaults: defaults)
        model.skip(.claude); model.skip(.voice)
        XCTAssertTrue(model.skipped.isEmpty)
        var status = SetupStatus(); status.claudeCLIFound = true; status.claudeLoggedIn = true
        status.seatsReady = true; status.hooksAndSkillsReady = true; status.plugin = .installed; status.teamSignedIn = true
        XCTAssertFalse(status.requiredDone)
        status.voiceReady = true
        XCTAssertTrue(status.requiredDone)
    }
    func testFaceViewsUseSharedSquircleAndNoCircle() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for file in ["Sources/Views/Shared/FaceView.swift", "Sources/Views/Shared/PortraitView.swift", "Sources/CommandCentre/CastStageView.swift"] {
            let code = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            XCTAssertFalse(code.contains("Circle()")); XCTAssertTrue(code.contains("AvatarShape"))
        }
        XCTAssertEqual(AgentPresentation.voiceLabel("am_michael"), "Michael (US)")
        XCTAssertEqual(AgentPresentation.voiceLabel("bm_george"), "George (UK)")
    }
}
private actor Lines {
    var values: [String]
    init(_ values: [String] = []) { self.values = values }
    func append(_ line: String, _ context: CastWorkContext) { values.append(line) }
}
