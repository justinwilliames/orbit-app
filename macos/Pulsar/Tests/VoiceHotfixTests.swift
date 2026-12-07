import AppKit
import AVFoundation
import Combine
import Kokoro
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor
final class VoicePermissionFixture: VoicePermissionProviding {
    var microphone: VoicePermission = .granted
    var speech: VoicePermission = .granted
    var microphoneRequests = 0, speechRequests = 0
    var grantOnRequest = true
    var settings: [Bool] = []
    func requestMicrophone() async { microphoneRequests += 1; microphone = grantOnRequest ? .granted : .denied }
    func requestSpeech() async { speechRequests += 1; speech = grantOnRequest ? .granted : .denied }
    func openSettings(forSpeech: Bool) { settings.append(forSpeech) }
}

@MainActor
private final class VoiceCaptureFixture: PushToTalkRecognizing {
    var failureOccurred: ((Error) -> Void)?
    var inputLevelChanged: ((Float) -> Void)?
    var starts = 0, cancels = 0
    var startGate: CheckedContinuation<Void, Never>?
    var finishGate: CheckedContinuation<String, Never>?
    var holdStart = false, holdFinish = false
    var failure: Error?
    func start() async throws {
        starts += 1
        if holdStart { await withCheckedContinuation { startGate = $0 } }
        if let failure { throw failure }
    }
    func finish() async throws -> String {
        if holdFinish { return await withCheckedContinuation { finishGate = $0 } }
        return "Public voice fixture"
    }
    func cancel() { cancels += 1 }
}

/// No run-loop timer or wall-time sleep drives the speech fixture.
@MainActor
private final class ManualAnimationTimeline {
    private(set) var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var ticks: [UUID: @MainActor () -> Void] = [:]
    var scheduledCount: Int { ticks.count }
    var timeline: AnimationTimeline {
        AnimationTimeline(now: { self.now }, uptime: { self.now.timeIntervalSince1970 }, schedule: { _, tick in
            let id = UUID()
            self.ticks[id] = tick
            return { self.ticks.removeValue(forKey: id) }
        })
    }
    func advance(by seconds: TimeInterval) {
        now.addTimeInterval(seconds)
        for tick in Array(ticks.values) { tick() }
    }
}

@MainActor
final class VoiceHotfixTests: XCTestCase {
    private func make(_ capture: VoiceCaptureFixture, _ permissions: VoicePermissionFixture) -> PushToTalk {
        PushToTalk(recognizer: capture, permissions: permissions, route: { _, _ in nil }, enqueue: { _ in })
    }
    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(1)
        while !condition(), Date() < deadline { try await SafeSleep.sleep(.milliseconds(1)) }
        XCTAssertTrue(condition())
    }
    func testClickStateTransitionsAndFeedbackUnder100ms() async throws {
        let capture = VoiceCaptureFixture(), permissions = VoicePermissionFixture()
        capture.holdStart = true; capture.holdFinish = true
        let talk = make(capture, permissions)
        let before = ContinuousClock.now
        talk.toggle()
        XCTAssertEqual(talk.state, .preparing)
        XCTAssertEqual(talk.hudLabel, "Starting…")
        XCTAssertLessThan(before.duration(to: .now), .milliseconds(100))
        try await waitFor { capture.startGate != nil }
        capture.startGate?.resume(); capture.startGate = nil
        try await waitFor { talk.isListening }
        XCTAssertEqual(talk.hudSymbol, "mic.fill")
        capture.inputLevelChanged?(0.65); XCTAssertEqual(talk.inputLevel, 0.65)
        talk.toggle(); XCTAssertEqual(talk.state, .finishing)
        XCTAssertEqual(talk.hudLabel, "Processing…"); XCTAssertEqual(talk.inputLevel, 0)
        try await waitFor { capture.finishGate != nil }
        capture.finishGate?.resume(returning: "Fixture"); capture.finishGate = nil
        try await waitFor { talk.state == .idle }
        XCTAssertEqual(talk.hudSymbol, "mic"); XCTAssertEqual(talk.hudLabel, "Push-to-talk")
        XCTAssertEqual(permissions.microphoneRequests + permissions.speechRequests, 0)
    }
    func testToolbarOnlyTogglesSpeechOutputOffscreen() async throws {
        _ = NSApplication.shared
        let capture = VoiceCaptureFixture(), permissions = VoicePermissionFixture()
        let talk = make(capture, permissions)
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        let config = PulsarConfig(storageRoot: storage)
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        let defaultsName = "VoiceToolbarFixture." + UUID().uuidString
        let defaults = try XCTUnwrap(TestDefaults.suite( defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let model = DashboardViewModel()
        let coordinator = ModuleToolbar.Coordinator(store: ModuleLayoutStore(defaults: defaults), viewModel: model)
        coordinator.voice = LiveVoiceToolbarView(viewModel: model, toggle: {
            try? config.set("PULSAR_MUTED", value: config.isMuted ? "0" : "1")
        })
        window.contentView = NSHostingView(rootView: Color.clear)
        coordinator.install(on: window); window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        try await SafeSleep.sleep(.milliseconds(50))
        let items = try XCTUnwrap(window.toolbar?.items)
        XCTAssertEqual(items.filter { $0.label == "Voice" }.count, 1)
        let host = try XCTUnwrap(items.first { $0.label == "Voice" }?.view)
        func find(_ object: AnyObject, _ identifier: String, depth: Int = 0) -> AnyObject? {
            guard depth < 30 else { return nil }
            if object.accessibilityIdentifier?() == identifier { return object }
            for child in object.accessibilityChildren?() ?? [] {
                if let found = find(child as AnyObject, identifier, depth: depth + 1) { return found }
            }
            return nil
        }
        let button = try XCTUnwrap(find(host, "voice-output"))
        XCTAssertNil(find(host, "voice-input"))
        XCTAssertTrue(button.accessibilityPerformPress?() ?? false)
        XCTAssertTrue(config.isMuted)
        XCTAssertTrue(button.accessibilityPerformPress?() ?? false)
        XCTAssertFalse(config.isMuted)
        XCTAssertEqual(talk.state, .idle); XCTAssertEqual(capture.starts, 0)
        XCTAssertEqual(permissions.microphoneRequests + permissions.speechRequests, 0)
        XCTAssertFalse(window.isOnAnyScreen)
    }

    func testProductionToolbarReflectsSpeechAndMeetingChanges() async throws {
        _ = NSApplication.shared
        let name = "Pulsar.VoiceToolbarUpdates." + UUID().uuidString
        let defaults = try XCTUnwrap(TestDefaults.suite( name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = DashboardViewModel()
        let meeting = MeetingAutoMute(defaults: defaults, apply: { _ in })
        let store = ModuleLayoutStore(defaults: defaults)
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Color.clear.background(
            ModuleToolbar(store: store, openSettings: {}, viewModel: model, meeting: meeting)))
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        try await SafeSleep.sleep(.milliseconds(100))
        func status() -> String? { window.toolbar?.items.first { $0.itemIdentifier.rawValue == "Pulsar.voice" }?.toolTip }
        XCTAssertEqual(status(), "Agents speak: on")
        // The exact event emitted by POST /settings (say.sh --mute/--unmute).
        for muted in [true, false, true] {
            let event = try XCTUnwrap(SSEEvent.decode(name: "settings", data: Data("{\"muted\":\(muted)}".utf8)))
            model.applySSEUpdate([event])
            XCTAssertEqual(model.isMuted, muted, "A single settings event updates the source")
            try await waitFor { status() == (muted ? "Agents speak: off" : "Agents speak: on") }
        }
        meeting.update(MeetingSignals(microphone: true))
        try await waitFor { status() == "Muted: meeting" }
        meeting.enabled = false
        try await waitFor { status() == "Agents speak: off" }
        XCTAssertFalse(window.isOnAnyScreen)
    }

    func testVoiceToolbarItemIsOneUnborderedCapsule() async throws {
        _ = NSApplication.shared
        let name = "Pulsar.VoiceCapsule." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Color.clear)
        defer { window.contentView = nil; window.close() }
        let coordinator = ModuleToolbar.Coordinator(store: ModuleLayoutStore(defaults: defaults), viewModel: DashboardViewModel(),
                                                    meeting: MeetingAutoMute(defaults: defaults, apply: { _ in }))
        coordinator.install(on: window); window.orderBack(nil)
        try await SafeSleep.sleep(.milliseconds(50))
        let item = try XCTUnwrap(window.toolbar?.items.first { $0.itemIdentifier.rawValue == "Pulsar.voice" })
        // A bordered item gets a second, larger system pill around the hosted capsule, and the
        // hover fill then floats inside it. The hosted capsule must be the only shape.
        XCTAssertFalse(item.isBordered)
        let view = try XCTUnwrap(item.view)
        XCTAssertEqual(view.frame.height, ToolbarCapsuleButtonStyle.height, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(view.frame.width, ToolbarCapsuleButtonStyle.minWidth - 0.5)
        XCTAssertFalse(window.isOnAnyScreen)
    }

    func testSpeechOutputSymbolsAndMeetingStatus() {
        let on = VoiceToolbarView(muted: false, meetingMuted: false, toggle: {})
        let off = VoiceToolbarView(muted: true, meetingMuted: false, toggle: {})
        let meeting = VoiceToolbarView(muted: false, meetingMuted: true, toggle: {})
        XCTAssertEqual(on.symbol, "speaker.wave.2"); XCTAssertEqual(on.status, "Agents speak: on")
        XCTAssertEqual(off.symbol, "speaker.slash"); XCTAssertEqual(off.status, "Agents speak: off")
        XCTAssertEqual(meeting.symbol, "speaker.slash"); XCTAssertEqual(meeting.status, "Muted: meeting")
    }

    func testHotkeyDefaultsOffAndOptInRoutesToComposerWithoutSending() async throws {
        let name = "VoiceHotkeyFixture." + UUID().uuidString
        let defaults = try XCTUnwrap(TestDefaults.suite( name))
        defer { defaults.removePersistentDomain(forName: name) }
        let capture = VoiceCaptureFixture(), permissions = VoicePermissionFixture()
        let model = NativeChatModel(resolve: { XCTFail("A draft must not launch CLI"); return nil })
        let talk = PushToTalk(recognizer: capture, permissions: permissions,
            route: { text, reply in model.stageVoiceText(text, reply: reply); return nil },
            enqueue: { _ in XCTFail("Unsent drafts have no reply") })
        let service = VoiceChatService(defaults: defaults, talk: talk)
        XCTAssertFalse(service.hotkeyEnabled)
        service.registerShortcut()
        XCTAssertFalse(service.shortcutRegistered)
        service.handleShortcut(pressed: true)
        XCTAssertEqual(capture.starts, 0); XCTAssertEqual(talk.state, .idle)
        XCTAssertTrue(model.draft.isEmpty)
        defaults.set(true, forKey: VoiceChatSettings.hotkeyEnabledKey)
        defaults.set(true, forKey: "voice.sendImmediately")
        service.handleShortcut(pressed: true)
        try await waitFor { talk.isListening }
        service.handleShortcut(pressed: false)
        try await waitFor { talk.state == .idle }
        XCTAssertEqual(model.draft, "Public voice fixture")
        XCTAssertTrue(model.entries.isEmpty); XCTAssertFalse(model.busy)
        defaults.set(false, forKey: VoiceChatSettings.hotkeyEnabledKey)
        service.registerShortcut()
        service.handleShortcut(pressed: true)
        XCTAssertEqual(capture.starts, 1); XCTAssertFalse(service.shortcutRegistered)
        service.stop()
    }

    func testFloatingHUDShowsCaptureAndPermissionHelpWithoutToolbarOrFocus() async throws {
        _ = NSApplication.shared
        let capture = VoiceCaptureFixture(), permissions = VoicePermissionFixture()
        permissions.microphone = .notDetermined
        let talk = make(capture, permissions)
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 368, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        let hud = VoiceInputHUDController(talk: talk, makeWindow: { window })
        hud.start(); defer { hud.stop() }
        talk.press()
        try await SafeSleep.sleep(.milliseconds(60))
        XCTAssertTrue(window.isVisible); XCTAssertFalse(window.isKeyWindow)
        XCTAssertTrue(UISnapshotHarness.visibleText(in: window).contains("allow microphone"))
        XCTAssertNil(window.toolbar); XCTAssertFalse(window.isOnAnyScreen)
        talk.showsHelp = false
        try await SafeSleep.sleep(.milliseconds(20))
        XCTAssertFalse(window.isVisible)
    }

    func testMeetingMuteCancelsAndBlocksInputUntilUnmute() async throws {
        let capture = VoiceCaptureFixture(), talk = make(capture, VoicePermissionFixture())
        talk.toggle(); try await waitFor { talk.isListening }
        talk.setMeetingMuted(true)
        XCTAssertEqual(talk.state, .idle); XCTAssertEqual(talk.inputLevel, 0)
        XCTAssertEqual(talk.hudLabel, "Muted: meeting"); XCTAssertEqual(talk.hudSymbol, "mic.slash.fill")
        talk.toggle(); XCTAssertEqual(capture.starts, 1)
        talk.setMeetingMuted(false); talk.toggle(); try await waitFor { talk.isListening }
        talk.cancel()
    }
    func testLateCancelledStartCannotCancelNextCaptureAndLiveErrorsAreVisible() async throws {
        let capture = VoiceCaptureFixture(); capture.holdStart = true
        let talk = make(capture, VoicePermissionFixture())
        talk.toggle(); try await waitFor { capture.startGate != nil }
        let oldStart = capture.startGate; capture.startGate = nil
        talk.toggle(); XCTAssertEqual(talk.state, .idle)
        capture.holdStart = false
        talk.toggle(); try await waitFor { talk.isListening }
        let cancels = capture.cancels
        oldStart?.resume()
        try await SafeSleep.sleep(.milliseconds(5))
        XCTAssertTrue(talk.isListening); XCTAssertEqual(capture.cancels, cancels)
        capture.failureOccurred?(OnDeviceSpeechRecognizer.Failure.noInput)
        XCTAssertEqual(talk.state, .idle); XCTAssertTrue(talk.showsHelp)
        XCTAssertTrue(talk.notice?.contains("microphone") == true)
    }
    func testUndeterminedExplainsBeforeRequestingAndAllowsBothPermissions() async throws {
        let capture = VoiceCaptureFixture(), permissions = VoicePermissionFixture()
        permissions.microphone = .notDetermined; permissions.speech = .notDetermined
        let talk = make(capture, permissions), before = ContinuousClock.now
        talk.toggle()
        XCTAssertTrue(talk.showsHelp); XCTAssertTrue(talk.permissionNeeded)
        XCTAssertLessThan(before.duration(to: .now), .milliseconds(100))
        XCTAssertEqual(capture.starts, 0); XCTAssertEqual(permissions.microphoneRequests, 0)
        talk.allowMicrophone(); try await waitFor { !talk.requestingPermission }
        XCTAssertEqual(permissions.microphoneRequests, 1); XCTAssertEqual(permissions.speechRequests, 1)
        XCTAssertTrue(talk.showsHelp); XCTAssertEqual(capture.starts, 0)
        talk.press(); try await waitFor { talk.isListening }
        XCTAssertFalse(talk.showsHelp); talk.cancel()
    }
    func testDeniedMicrophoneAndSpeechOpenTheirOwnSettingsPane() async throws {
        for speechDenied in [false, true] {
            let capture = VoiceCaptureFixture(), permissions = VoicePermissionFixture()
            if speechDenied { permissions.speech = .denied } else { permissions.microphone = .denied }
            let talk = make(capture, permissions)
            talk.toggle(); XCTAssertTrue(talk.permissionDenied); XCTAssertTrue(talk.showsHelp)
            XCTAssertTrue(talk.notice?.contains("System Settings") == true)
            talk.openPermissionSettings(); XCTAssertEqual(permissions.settings, [speechDenied])
            XCTAssertEqual(capture.starts, 0); XCTAssertEqual(permissions.microphoneRequests, 0)
            permissions.microphone = .granted; permissions.speech = .granted
            talk.toggle(); try await waitFor { talk.isListening }; talk.cancel()
        }
    }
    func testUnrequestedMicrophoneStillOffersRequestWhenSpeechWasDenied() async throws {
        let capture = VoiceCaptureFixture(), permissions = VoicePermissionFixture()
        permissions.microphone = .notDetermined; permissions.speech = .denied
        let talk = make(capture, permissions)
        talk.toggle(); XCTAssertTrue(talk.permissionNeeded); XCTAssertFalse(talk.permissionDenied)
        XCTAssertEqual(permissions.microphoneRequests, 0)
        talk.allowMicrophone(); try await waitFor { talk.permissionDenied }
        XCTAssertEqual(permissions.microphoneRequests, 1); XCTAssertEqual(permissions.speechRequests, 0)
        XCTAssertEqual(capture.starts, 0)
        talk.openPermissionSettings(); XCTAssertEqual(permissions.settings, [true])
    }
    func testRefusedRequestAndRecognitionFailureAreVisible() async throws {
        let capture = VoiceCaptureFixture(), permissions = VoicePermissionFixture()
        permissions.microphone = .notDetermined; permissions.grantOnRequest = false
        let talk = make(capture, permissions)
        talk.toggle(); talk.allowMicrophone(); try await waitFor { talk.permissionDenied }
        XCTAssertTrue(talk.showsHelp); XCTAssertEqual(capture.starts, 0)
        permissions.microphone = .granted
        capture.failure = OnDeviceSpeechRecognizer.Failure.unavailable
        talk.toggle(); try await waitFor { capture.starts == 1 && talk.state == .idle }
        XCTAssertTrue(talk.showsHelp); XCTAssertTrue(talk.notice?.contains("On-device") == true)
    }
    func testSpeechBypassesStateBatchWithin50msAndKeepsWireOrder() async throws {
        var result: [SSEEvent] = []
        let received = expectation(description: "Speech clock delivered immediately")
        let before = ContinuousClock.now
        let receivedAt = Date()
        let client = SSEClient(url: URL(string: "http://127.0.0.1:1/events")!) { events, _ in
            result += events
            if events.contains(where: { if case .voiceActive = $0 { return true }; return false }) {
                XCTAssertLessThan(before.duration(to: .now), .milliseconds(50))
                print(String(format: "VOICE_PROOF speech_delivery_ms=%.3f", Date().timeIntervalSince(receivedAt) * 1000))
                received.fulfill()
            }
        }
        defer { client.disconnect() }
        client.receive(Data("event: drones_in_flight\ndata: {\"drones\":{}}\n\nevent: voice_active\ndata: {\"id\":\"fixture\",\"type\":\"clock\",\"offset\":0.1}\n\n".utf8))
        await fulfillment(of: [received], timeout: 0.2)
        XCTAssertEqual(result.count, 2)
        guard result.count == 2, case .drones = result[0], case .voiceActive = result[1] else { return XCTFail("Wire order") }
    }
    func testEnvelopeMouthFramesSilenceAndPlaybackEnd() {
        let sync = LipSyncEngine()
        sync.start(voiceName: "fixture", envelope: [0, 1, 1, 0, 0.5, 0], chunkMs: 16)
        sync.sample(elapsed: 0); XCTAssertEqual(sync.amplitude, 0)
        sync.sample(elapsed: 0.016)
        XCTAssertGreaterThanOrEqual(MouthFrames(amplitude: sync.amplitude).lower, 3)
        sync.sample(elapsed: 0.032); XCTAssertGreaterThan(sync.amplitude, 0.95)
        sync.sample(elapsed: 0.048); XCTAssertEqual(sync.amplitude, 0)
        sync.sample(elapsed: 0.064); XCTAssertEqual(MouthFrames(amplitude: sync.amplitude).lower, 1)
        sync.sample(elapsed: 0.096)
        XCTAssertEqual(sync.amplitude, 0); XCTAssertFalse(sync.isActive)
        XCTAssertEqual(MouthFrames(amplitude: sync.amplitude).lower, 0)
    }
    func testWAVEnvelopeUses16msRMSWindows() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 384 * 4))
        buffer.frameLength = 384 * 4
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<Int(buffer.frameLength) { samples[i] = i < 384 || i >= 1152 ? 0 : i < 768 ? 0.5 : 0.25 }
        do { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: buffer) }
        let envelope = extractEnvelope(url: url, chunkMs: 16)
        XCTAssertEqual(envelope.count, 4)
        XCTAssertEqual(envelope[0], 0); XCTAssertEqual(envelope[1], 1, accuracy: 0.01)
        XCTAssertEqual(envelope[2], 0.5, accuracy: 0.01); XCTAssertEqual(envelope[3], 0)
    }
    func testKokoroTokenDurationsProduceAlignedVisemesAndTravelWithCachedWAV() throws {
        let timings = KPipeline.alignPhonemes("m?a", vocab: ["m": 1, "a": 2], durations: [1, 2, 3, 1],
            sampleCount: 1680, sampleRate: 24000, offset: 0.15)
        XCTAssertEqual(timings.map(\.phoneme), ["m", "a"])
        XCTAssertEqual(timings[0].start, 0.16, accuracy: 0.0001)
        XCTAssertEqual(timings[0].end, 0.18, accuracy: 0.0001)
        XCTAssertEqual(timings[1].end, 0.21, accuracy: 0.0001)
        XCTAssertTrue(KPipeline.alignPhonemes("a", vocab: ["a": 1], durations: [], sampleCount: 1, sampleRate: 24000).isEmpty)
        let cues = timings.map { SpeechViseme(start: $0.start, end: $0.end, aperture: SpeechViseme.aperture(for: $0.phoneme)) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        let copy = url.deletingPathExtension().appendingPathExtension("cached.wav")
        defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: copy) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 6000))
        buffer.frameLength = 6000
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<6000 { samples[i] = 0.5 }
        do { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: buffer) }
        let envelopeBefore = extractEnvelope(url: url, chunkMs: 16)
        try SpeechAudioMetadata.write(cues, to: url)
        try FileManager.default.copyItem(at: url, to: copy)
        XCTAssertEqual(SpeechAudioMetadata.read(from: copy), cues)
        XCTAssertEqual(extractEnvelope(url: copy, chunkMs: 16), envelopeBefore)
        let sync = LipSyncEngine()
        sync.start(voiceName: "fixture", envelope: envelopeBefore, chunkMs: 16, visemes: cues)
        sync.sample(elapsed: 0.165); XCTAssertEqual(sync.amplitude, 0, "Bilabial closure follows the audio's token clock")
        sync.sample(elapsed: 0.195); XCTAssertGreaterThan(sync.amplitude, 0.9, "Vowel uses the open frames")
        sync.sample(elapsed: 0.26); XCTAssertEqual(sync.amplitude, 0); XCTAssertFalse(sync.isActive)
        XCTAssertEqual(SpeechViseme.aperture(for: "f"), 0.25)
    }

    private func speechEvent(_ type: String, started: Bool = false, id: String = "fixture") throws -> VoiceActiveEvent {
        var value: [String: Any] = ["id": id, "type": type, "voice": "fixture", "agent": "pulsar", "text": "Fixture spoken words", "duration": 0.16, "envelope": [0, 1, 0.5, 0], "chunk_ms": 16]
        if started { value["audio_started_at"] = Date().timeIntervalSince1970 }
        return try JSONDecoder().decode(VoiceActiveEvent.self, from: JSONSerialization.data(withJSONObject: value))
    }
    func testPlaybackStartAndEndGateEverySpeakingSurfaceAndReveal() throws {
        let vm = DashboardViewModel()
        vm.applySSEUpdate([.voiceActive(try speechEvent("speak"))])
        XCTAssertFalse(vm.playback.speechAnimationActive, "Text fallback must not animate a silent speaker")
        vm.applySSEUpdate([.voiceActive(try speechEvent("clock", started: true))])
        XCTAssertTrue(vm.playback.speechAnimationActive); XCTAssertTrue(vm.lipSync.isActive)
        vm.playback.elapsed = 0.1
        XCTAssertFalse(vm.playback.revealedText.isEmpty)
        let before = ContinuousClock.now
        vm.applySSEUpdate([.voiceActive(try speechEvent("ended"))])
        XCTAssertLessThan(before.duration(to: .now), .seconds(1))
        XCTAssertFalse(vm.playback.speechAnimationActive); XCTAssertFalse(vm.lipSync.isActive)
        XCTAssertEqual(vm.lipSync.amplitude, 0)
        XCTAssertEqual(vm.playback.stage.category, "pulsar")
    }

    func testSpeechAnimatesOnlyVisibleAgentsAndNeverCreatesAWindow() async throws {
        _ = NSApplication.shared
        let name = "Pulsar.SpeechSurface." + UUID().uuidString
        let defaults = try XCTUnwrap(TestDefaults.suite( name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleLayoutStore(defaults: defaults)
        store.reveal(.cast)
        if store.layout.collapsed.contains(.cast) { store.toggleCollapse(.cast) }
        store.expand(.cast)
        let clock = ManualAnimationTimeline()
        let model = DashboardViewModel()
        model.lipSync = LipSyncEngine(timeline: clock.timeline)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        model.playback = PlaybackState(spokenHistoryURL: root.appendingPathComponent("speech.jsonl"), timeline: clock.timeline)
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 900), styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        window.simulatedOcclusion = .visible
        let workspace = ModuleWorkspaceView(store: store) { id, visibility in
            if id == .cast {
                return NSHostingView(rootView: ModuleHostedContent(visibility: visibility,
                    content: AgentBar(viewModel: model, sessions: LiveSessionStore.shared, embedded: true)))
            }
            return NSTextField(labelWithString: id.title)
        }
        window.contentView = workspace; window.orderBack(nil)
        workspace.frame.size = CGSize(width: 700, height: 900); workspace.refresh()
        defer {
            if let end = try? speechEvent("ended", id: model.playback.currentId ?? "") {
                model.applySSEUpdate([.voiceActive(end)])
            }
            window.orderOut(nil); window.contentView = nil; window.close()
        }
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        func speaking(_ object: AnyObject, depth: Int = 0) -> Bool {
            guard depth < 35 else { return false }
            let selector = NSSelectorFromString("accessibilityValue")
            if object.accessibilityIdentifier?() == "cast-head-pulsar",
               let native = object as? NSObject, native.responds(to: selector),
               native.perform(selector)?.takeUnretainedValue() as? String == "Speaking" { return true }
            return (object.accessibilityChildren?() ?? []).contains { speaking($0 as AnyObject, depth: depth + 1) }
        }
        func waitForSpeaking(_ expected: Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
            let deadline = Date().addingTimeInterval(3)
            repeat {
                workspace.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if speaking(workspace) == expected { return }
                try await SafeSleep.sleep(.milliseconds(1))
            } while Date() < deadline
            XCTFail("Expected speaking=\(expected)", file: file, line: line)
        }
        workspace.layoutSubtreeIfNeeded()
        let windows = Set(NSApp.windows.map(ObjectIdentifier.init))
        // Feed the same audio-start event as the player's progressing clock.
        // No physical audio device is needed in restricted/headless runners.
        func startSpeech(_ id: String) throws {
            var raw: [String: Any] = ["id": id, "type": "speak", "voice": "fixture", "agent": "pulsar",
                "text": "Public audio fixture", "duration": 30, "envelope": [0, 1, 0.4], "chunk_ms": 1000,
                "audio_started_at": clock.now.timeIntervalSince1970]
            raw["queued"] = 0
            let event = try JSONDecoder().decode(VoiceActiveEvent.self, from: JSONSerialization.data(withJSONObject: raw))
            model.applySSEUpdate([.voiceActive(event)])
        }
        try startSpeech("visible")
        try await waitForSpeaking(true)
        XCTAssertTrue(model.lipSync.isActive)
        XCTAssertEqual(clock.scheduledCount, 2)
        let closedFrame = MouthFrames(amplitude: model.lipSync.amplitude).lower
        XCTAssertEqual(closedFrame, 0)
        clock.advance(by: 1.1)
        XCTAssertEqual(model.playback.elapsed, 1.1, accuracy: 0.0001)
        XCTAssertGreaterThan(MouthFrames(amplitude: model.lipSync.amplitude).lower, closedFrame, "Speaking must advance the portrait's mouth frame")
        XCTAssertEqual(Set(NSApp.windows.map(ObjectIdentifier.init)), windows)

        window.simulatedMiniaturized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        try startSpeech("minimised")
        let elapsed = model.playback.elapsed
        clock.advance(by: 0.25)
        XCTAssertGreaterThan(model.playback.elapsed, elapsed, "The audio playback clock continues while minimised")
        try await waitForSpeaking(false); XCTAssertTrue(model.playback.isPlaying)
        XCTAssertEqual(Set(NSApp.windows.map(ObjectIdentifier.init)), windows)
        window.simulatedMiniaturized = false
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        try await waitForSpeaking(true)

        store.expand(nil); store.toggleCollapse(.cast, narrow: workspace.isNarrow)
        try startSpeech("collapsed")
        clock.advance(by: 0.25)
        try await waitForSpeaking(false); XCTAssertTrue(model.playback.isPlaying)
        XCTAssertEqual(Set(NSApp.windows.map(ObjectIdentifier.init)), windows)
        store.hide(.cast)
        try startSpeech("removed")
        clock.advance(by: 0.25)
        try await waitForSpeaking(false); XCTAssertTrue(model.playback.isPlaying)
        XCTAssertEqual(Set(NSApp.windows.map(ObjectIdentifier.init)), windows)
        store.reveal(.cast)
        if store.layout.collapsed.contains(.cast) { store.toggleCollapse(.cast) }
        store.expand(.cast)
        try await waitForSpeaking(true)
        model.applySSEUpdate([.voiceActive(try speechEvent("ended", id: "removed"))])
        try await waitForSpeaking(false)
        XCTAssertFalse(model.playback.speechAnimationActive)
        XCTAssertFalse(model.lipSync.isActive)
        XCTAssertEqual(MouthFrames(amplitude: model.lipSync.amplitude).lower, closedFrame)
        XCTAssertEqual(clock.scheduledCount, 0, "Ending speech must cancel both animation clocks")
        let stoppedElapsed = model.playback.elapsed
        clock.advance(by: 2)
        XCTAssertEqual(model.playback.elapsed, stoppedElapsed)
        XCTAssertEqual(model.lipSync.amplitude, 0)
        XCTAssertEqual(Set(NSApp.windows.map(ObjectIdentifier.init)), windows)
        window.orderOut(nil)
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        try startSpeech("hidden")
        clock.advance(by: 0.25)
        try await waitForSpeaking(false); XCTAssertTrue(model.playback.isPlaying)
        XCTAssertEqual(Set(NSApp.windows.map(ObjectIdentifier.init)), windows)
        XCTAssertFalse(window.isOnAnyScreen)
    }

    func testPlaybackDeadlineStopsWithoutEndEventAndIgnoresStaleEnds() async throws {
        let vm = DashboardViewModel()
        vm.applySSEUpdate([.voiceActive(try speechEvent("speak", started: true))])
        vm.applySSEUpdate([.voiceActive(try speechEvent("ended", id: "old-line"))])
        XCTAssertTrue(vm.playback.speechAnimationActive)
        try await SafeSleep.sleep(.milliseconds(800))
        XCTAssertFalse(vm.playback.speechAnimationActive)
        XCTAssertEqual(vm.lipSync.amplitude, 0); XCTAssertFalse(vm.lipSync.isActive)
    }

    func testOffscreenHUDEveryStateLightAndDark() async throws {
        guard let path = ProcessInfo.processInfo.environment["PULSAR_VOICE_PROOF"] else { throw XCTSkip("Set PULSAR_VOICE_PROOF for offscreen captures") }
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for dark in [false, true] {
            for state in ["off", "starting", "listening", "processing", "meeting-muted", "permission-needed", "permission-denied", "error"] {
                let capture = VoiceCaptureFixture(), permissions = VoicePermissionFixture()
                let talk = make(capture, permissions)
                capture.holdStart = state == "starting"; capture.holdFinish = state == "processing"
                if state == "permission-needed" { permissions.microphone = .notDetermined; permissions.speech = .notDetermined }
                if state == "permission-denied" { permissions.microphone = .denied }
                if state == "error" { capture.failure = OnDeviceSpeechRecognizer.Failure.unavailable }
                if !["off", "meeting-muted"].contains(state) { talk.toggle() }
                if ["listening", "processing"].contains(state) { try await waitFor { talk.isListening }; capture.inputLevelChanged?(0.72) }
                if state == "processing" { talk.toggle(); try await waitFor { capture.finishGate != nil } }
                if state == "starting" { try await waitFor { capture.startGate != nil } }
                if state == "error" { try await waitFor { capture.starts == 1 && talk.state == .idle } }
                if state == "meeting-muted" { talk.setMeetingMuted(true) }
                // Render the actual production control and help content without an on-screen popover.
                talk.showsHelp = state.hasPrefix("permission") || state == "error"
                let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 390, height: 380), styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 12) {
                    VoiceInputHUD(talk: talk)
                    Spacer(minLength: 0)
                }.padding(16).frame(width: 390, height: 380, alignment: .topLeading)
                    .background(dark ? Color(NSColor.windowBackgroundColor) : Color.white)
                    .environment(\.colorScheme, dark ? .dark : .light))
                window.contentView = host; window.orderFront(nil)
                try await SafeSleep.sleep(.milliseconds(35))
                host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                XCTAssertGreaterThan(UISnapshotHarness.pixelVariance(bitmap), 5)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("hud-\(state)-\(dark ? "dark" : "light").png"))
                XCTAssertFalse(window.isOnAnyScreen)
                window.contentView = nil; window.close()
                capture.startGate?.resume(); capture.finishGate?.resume(returning: "Fixture"); talk.cancel()
            }
        }
    }
}

@MainActor
extension VoiceHotfixTests {
    func testOffscreenSpeechToolbarAndSettingsLightAndDark() async throws {
        guard let path = ProcessInfo.processInfo.environment["PULSAR_VOICE_PROOF"] else { throw XCTSkip("Set PULSAR_VOICE_PROOF for offscreen captures") }
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = "Pulsar.VoiceScreenshots." + UUID().uuidString
        let defaults = try XCTUnwrap(TestDefaults.suite( name))
        defer { defaults.removePersistentDomain(forName: name) }
        func save(_ view: NSView, _ name: String) throws {
            view.layoutSubtreeIfNeeded(); view.displayIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            XCTAssertGreaterThan(UISnapshotHarness.pixelVariance(bitmap), 5)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
        }
        for dark in [false, true] {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let suffix = dark ? "dark" : "light"
            for state in ["on", "off", "meeting-muted"] {
                let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 60), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
                window.appearance = appearance
                window.contentView = NSHostingView(rootView: DesignTokens.surface.environment(\.colorScheme, dark ? .dark : .light))
                let model = DashboardViewModel()
                model.settings = try JSONDecoder().decode(DaemonSettings.self, from: Data("{\"muted\":\(state == "off")}".utf8))
                let meeting = MeetingAutoMute(defaults: defaults, apply: { _ in })
                meeting.update(MeetingSignals(microphone: state == "meeting-muted"))
                let coordinator = ModuleToolbar.Coordinator(store: ModuleLayoutStore(defaults: defaults), viewModel: model)
                coordinator.voice = LiveVoiceToolbarView(viewModel: model, meeting: meeting, toggle: {})
                coordinator.install(on: window)
                window.orderBack(nil)
                try await SafeSleep.sleep(.milliseconds(80))
                try save(try XCTUnwrap(window.contentView?.superview), "toolbar-\(state)-\(suffix)")
                XCTAssertFalse(window.isOnAnyScreen)
                window.contentView = nil; window.close()
            }
            for enabled in [false, true] {
                defaults.set(enabled, forKey: VoiceChatSettings.hotkeyEnabledKey)
                let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 250), styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = appearance
                let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 16) {
                    Text("Settings › Voice").font(.title2.weight(.semibold))
                    PushToTalkHotkeySettingsView(defaults: defaults, shortcutChanged: {})
                    Spacer(minLength: 0)
                }.padding(24).frame(width: 640, height: 250).background(DesignTokens.surface)
                    .environment(\.colorScheme, dark ? .dark : .light))
                window.contentView = host; window.orderBack(nil)
                try await SafeSleep.sleep(.milliseconds(60))
                let text = UISnapshotHarness.visibleText(in: window)
                XCTAssertTrue(text.contains("push-to-talk hotkey"), text)
                try save(host, "settings-hotkey-\(enabled ? "on" : "off")-\(suffix)")
                XCTAssertFalse(window.isOnAnyScreen)
                window.contentView = nil; window.close()
            }
        }
    }
}
