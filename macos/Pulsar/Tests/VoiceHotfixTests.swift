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
        XCTAssertEqual(talk.toolbarLabel, "Starting…")
        XCTAssertLessThan(before.duration(to: .now), .milliseconds(100))
        try await waitFor { capture.startGate != nil }
        capture.startGate?.resume(); capture.startGate = nil
        try await waitFor { talk.isListening }
        XCTAssertEqual(talk.toolbarSymbol, "mic.fill")
        capture.inputLevelChanged?(0.65); XCTAssertEqual(talk.inputLevel, 0.65)
        talk.toggle(); XCTAssertEqual(talk.state, .finishing)
        XCTAssertEqual(talk.toolbarLabel, "Processing…"); XCTAssertEqual(talk.inputLevel, 0)
        try await waitFor { capture.finishGate != nil }
        capture.finishGate?.resume(returning: "Fixture"); capture.finishGate = nil
        try await waitFor { talk.state == .idle }
        XCTAssertEqual(talk.toolbarSymbol, "mic"); XCTAssertEqual(talk.toolbarLabel, "Voice off")
        XCTAssertEqual(permissions.microphoneRequests + permissions.speechRequests, 0)
    }
    func testProductionButtonClickRendersFeedbackWithin100msOffscreen() async throws {
        _ = NSApplication.shared
        let capture = VoiceCaptureFixture(); capture.holdStart = true
        let talk = make(capture, VoicePermissionFixture())
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 240, height: 50), styleMask: [.borderless], backing: .buffered, defer: false)
        let defaultsName = "VoiceToolbarFixture." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let coordinator = ModuleToolbar.Coordinator(store: ModuleLayoutStore(defaults: defaults), talk: talk)
        let toolbar = NSToolbar(identifier: "voice-fixture")
        let item = try XCTUnwrap(coordinator.toolbar(toolbar, itemForItemIdentifier: .init("Pulsar.voice"), willBeInsertedIntoToolbar: true))
        let host = try XCTUnwrap(item.view)
        window.contentView = host; window.orderFront(nil)
        defer { capture.startGate?.resume(); talk.cancel(); window.contentView = nil; window.close() }
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        try await SafeSleep.sleep(.milliseconds(50))
        host.layoutSubtreeIfNeeded()
        func find(_ object: AnyObject, depth: Int = 0) -> AnyObject? {
            guard depth < 30 else { return nil }
            if object.accessibilityIdentifier?() == "voice-input" { return object }
            for child in object.accessibilityChildren?() ?? [] {
                if let found = find(child as AnyObject, depth: depth + 1) { return found }
            }
            return nil
        }
        let button = try XCTUnwrap(find(host))
        let start = ContinuousClock.now
        let clickedAt = Date()
        XCTAssertTrue(button.accessibilityPerformPress?() ?? false)
        XCTAssertEqual(talk.state, .preparing)
        try await SafeSleep.sleep(.milliseconds(1))
        host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
        XCTAssertTrue(UISnapshotHarness.visibleText(in: window).contains("starting"))
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(100))
        print(String(format: "VOICE_PROOF click_to_render_ms=%.3f", Date().timeIntervalSince(clickedAt) * 1000))
        XCTAssertFalse(window.isOnAnyScreen)
    }
    func testMeetingMuteCancelsAndBlocksInputUntilUnmute() async throws {
        let capture = VoiceCaptureFixture(), talk = make(capture, VoicePermissionFixture())
        talk.toggle(); try await waitFor { talk.isListening }
        talk.setMeetingMuted(true)
        XCTAssertEqual(talk.state, .idle); XCTAssertEqual(talk.inputLevel, 0)
        XCTAssertEqual(talk.toolbarLabel, "Muted: meeting"); XCTAssertEqual(talk.toolbarSymbol, "mic.slash.fill")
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
        talk.allowMicrophone(); try await waitFor { talk.isListening }
        XCTAssertEqual(permissions.microphoneRequests, 1); XCTAssertEqual(permissions.speechRequests, 1)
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
        let now = Date()
        XCTAssertGreaterThan(LiveMapActivity.deadline(rows: [], waiting: [], stale: false, speaking: vm.playback.speechAnimationActive, replay: false, now: now), now)
        vm.playback.elapsed = 0.1
        XCTAssertFalse(vm.playback.revealedText.isEmpty)
        let before = ContinuousClock.now
        vm.applySSEUpdate([.voiceActive(try speechEvent("ended"))])
        XCTAssertLessThan(before.duration(to: .now), .seconds(1))
        XCTAssertFalse(vm.playback.speechAnimationActive); XCTAssertFalse(vm.lipSync.isActive)
        XCTAssertEqual(vm.lipSync.amplitude, 0)
        XCTAssertEqual(vm.playback.stage.category, "pulsar")
        XCTAssertEqual(LiveMapActivity.deadline(rows: [], waiting: [], stale: false, speaking: vm.playback.speechAnimationActive, replay: false, now: now), now)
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

    func testOffscreenToolbarEveryStateLightAndDark() async throws {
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
                talk.showsHelp = false
                let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 390, height: 230), styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 12) {
                    VoiceToolbarView(talk: talk)
                    if state.hasPrefix("permission") || state == "error" { VoiceInputHelp(talk: talk) }
                    Spacer(minLength: 0)
                }.padding(16).frame(width: 390, height: 230, alignment: .topLeading)
                    .background(dark ? Color(NSColor.windowBackgroundColor) : Color.white)
                    .environment(\.colorScheme, dark ? .dark : .light))
                window.contentView = host; window.orderFront(nil)
                try await SafeSleep.sleep(.milliseconds(35))
                host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                XCTAssertGreaterThan(UISnapshotHarness.pixelVariance(bitmap), 5)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("\(state)-\(dark ? "dark" : "light").png"))
                XCTAssertFalse(window.isOnAnyScreen)
                window.contentView = nil; window.close()
                capture.startGate?.resume(); capture.finishGate?.resume(returning: "Fixture"); talk.cancel()
            }
        }
    }
}
