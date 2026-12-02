import AppKit
import XCTest
@testable import Pulsar

@MainActor
private final class FakeHoldRecognizer: PushToTalkRecognizing {
    var starts = 0, finishes = 0, cancels = 0
    var recognised = "Public fixture message"
    var failure: Error?
    var suspended: CheckedContinuation<Void, Never>?
    var suspendStart = false
    func start() async throws {
        starts += 1
        if suspendStart { await withCheckedContinuation { suspended = $0 } }
        if let failure { throw failure }
    }
    func finish() async throws -> String { finishes += 1; return recognised }
    func cancel() { cancels += 1 }
}

@MainActor
private final class VoiceFixtureTransport: ChatTransport {
    var writes: [Data] = []
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> { AsyncStream { _ in } }
    func write(_ data: Data) throws { writes.append(data) }
    func interrupt() throws {}
    func stop() {}
}

private actor MeetingFixtureBroadcaster: SSEBroadcasterProtocol {
    var events: [String] = []
    func broadcast(event: String, json: String) async { events.append(json) }
}

final class VoiceChatMeetingTests: XCTestCase {
    private var package: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent() }
    @MainActor
    private func drain(until done: () -> Bool) async {
        for _ in 0..<200 { if done() { return }; await Task.yield() }
        XCTAssertTrue(done(), "Async fixture didn't finish")
    }
    @MainActor
    func testShortcutPressReleaseRoutesFakeRecognitionAndSpeaksOneBoundedSummary() async {
        let recognizer = FakeHoldRecognizer()
        var routed: [String] = [], spoken: [String] = []
        var respond: ((String) -> Void)?
        let talk = PushToTalk(recognizer: recognizer, permissions: VoicePermissionFixture(), route: { text, reply in
            routed.append(text); respond = reply; return nil
        }, enqueue: { spoken.append($0) })
        talk.press(); talk.press()
        await drain { talk.isListening }
        XCTAssertEqual(recognizer.starts, 1); XCTAssertTrue(routed.isEmpty)
        talk.release(); talk.release()
        await drain { talk.state == .idle }
        XCTAssertEqual(recognizer.finishes, 1); XCTAssertEqual(routed, [recognizer.recognised])
        let full = "**The change is ready.**\n" + String(repeating: "Additional detail. ", count: 40)
        respond?(full); respond?(full)
        XCTAssertEqual(spoken, ["The change is ready."])
        XCTAssertLessThanOrEqual(PushToTalk.summary(String(repeating: "word ", count: 100)).count, 200)
        XCTAssertFalse(PushToTalk.summary(full).contains("\n"))
    }
    @MainActor
    func testReleaseDuringPermissionSetupCancelsWithoutSendingOrReopeningMic() async {
        let recognizer = FakeHoldRecognizer(); recognizer.suspendStart = true
        var routed = false
        let talk = PushToTalk(recognizer: recognizer, permissions: VoicePermissionFixture(), route: { _, _ in routed = true; return nil }, enqueue: { _ in XCTFail("No reply") })
        talk.press(); await drain { recognizer.suspended != nil }
        talk.release(); recognizer.suspended?.resume(); recognizer.suspended = nil
        await drain { talk.state == .idle }
        XCTAssertFalse(talk.isListening); XCTAssertFalse(routed); XCTAssertEqual(recognizer.finishes, 0)
    }
    @MainActor
    func testUnavailableRecognitionDoesNotRouteOrSpeak() async {
        let recognizer = FakeHoldRecognizer(); recognizer.failure = OnDeviceSpeechRecognizer.Failure.unavailable
        let talk = PushToTalk(recognizer: recognizer, permissions: VoicePermissionFixture(), route: { _, _ in XCTFail("Must not route"); return nil }, enqueue: { _ in XCTFail("Must not speak") })
        talk.press(); await drain { talk.state == .idle }; talk.release()
        XCTAssertTrue(talk.notice?.contains("On-device") == true)
        XCTAssertEqual(recognizer.finishes, 0)
    }
    @MainActor
    func testNativeVoiceTurnKeepsFullReplyAndDraftAndCompletesOnce() async throws {
        let transport = VoiceFixtureTransport()
        let chat = NativeChatModel(transport: transport, resolve: { URL(fileURLWithPath: "/fixture/claude") })
        chat.draft = "Unsent existing draft"
        var replies: [String] = []
        chat.sendVoiceText("Recognised fixture", reply: { replies.append($0) })
        XCTAssertEqual(chat.draft, "Unsent existing draft"); XCTAssertEqual(transport.writes.count, 1)
        let full = "A short summary. " + String(repeating: "More context. ", count: 40)
        let assistant: [String: Any] = ["type": "assistant", "message": ["content": [["type": "text", "text": full]]]]
        func feed(_ object: [String: Any]) throws { chat.receive(try JSONSerialization.data(withJSONObject: object) + Data([10])) }
        try feed(assistant); XCTAssertTrue(replies.isEmpty)
        try feed(["type": "result"]); try feed(["type": "result"])
        XCTAssertEqual(replies, [full]); XCTAssertEqual(chat.entries.last?.text, full)
        chat.disconnect()
    }
    @MainActor
    func testVoiceSummaryUsesFinalAssistantReplyAfterToolProgress() throws {
        let chat = NativeChatModel(transport: VoiceFixtureTransport(), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        var spoken: [String] = []
        chat.sendVoiceText("Voice fixture", reply: { spoken.append(PushToTalk.summary($0)) })
        func feed(_ object: [String: Any]) throws { chat.receive(try JSONSerialization.data(withJSONObject: object) + Data([10])) }
        try feed(["type": "assistant", "message": ["content": [["type": "text", "text": "I will inspect the fixture."]]]])
        try feed(["type": "stream_event", "event": ["type": "message_start"]])
        try feed(["type": "assistant", "message": ["content": [["type": "text", "text": "The fixture checks passed. Full details remain here."]]]])
        try feed(["type": "result"])
        XCTAssertEqual(spoken, ["The fixture checks passed."])
        XCTAssertEqual(chat.entries.filter { $0.kind == .assistant }.count, 2)
        chat.disconnect()
    }

    @MainActor
    func testUnavailableNativeChatRetainsVoiceTextAlongsideExistingDraft() {
        let transport = VoiceFixtureTransport()
        let chat = NativeChatModel(transport: transport, resolve: { nil })
        chat.draft = "Unsent existing draft"
        chat.sendVoiceText("Voice fixture", reply: { _ in XCTFail("No reply without a CLI") })
        XCTAssertEqual(chat.draft, "Unsent existing draft\n\nVoice fixture")
        XCTAssertTrue(transport.writes.isEmpty)
    }

    @MainActor
    func testQueuedVoiceRepliesStayWithTheirOwnTurns() throws {
        let chat = NativeChatModel(transport: VoiceFixtureTransport(), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        var replies: [String] = []
        chat.draft = "Typed turn"; chat.sendDraft()
        chat.sendVoiceText("Voice turn", reply: { replies.append($0) })
        func turn(_ text: String) throws {
            let objects: [[String: Any]] = [["type": "assistant", "message": ["content": [["type": "text", "text": text]]]], ["type": "result"]]
            for object in objects {
                chat.receive(try JSONSerialization.data(withJSONObject: object) + Data([10]))
            }
        }
        try turn("Typed reply."); XCTAssertTrue(replies.isEmpty)
        try turn("Voice reply."); XCTAssertEqual(replies, ["Voice reply."])
        chat.disconnect()
    }
    @MainActor
    func testMeetingSignalsMuteImmediatelyAndDebounceForThirtySeconds() throws {
        let name = "VoiceMeetingFixture.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        var now = Date(timeIntervalSince1970: 100), applied: [Bool] = []
        let meeting = MeetingAutoMute(defaults: defaults, now: { now }, apply: { applied.append($0) })
        XCTAssertTrue(meeting.enabled); XCTAssertFalse(meeting.calendarEnabled)
        meeting.update(MeetingSignals(microphone: true)); XCTAssertTrue(meeting.isMuted)
        meeting.update(MeetingSignals()); now += 29; meeting.tick(); XCTAssertTrue(meeting.isMuted)
        meeting.update(MeetingSignals(camera: true)); now += 2; meeting.tick(); XCTAssertTrue(meeting.isMuted)
        meeting.update(MeetingSignals()); now += 29; meeting.tick(); XCTAssertTrue(meeting.isMuted)
        now += 1; meeting.tick(); XCTAssertFalse(meeting.isMuted)
        XCTAssertEqual(applied, [true, false])
        meeting.update(MeetingSignals(camera: true)); meeting.enabled = false; XCTAssertFalse(meeting.isMuted)
    }
    @MainActor
    func testOwnMicrophoneIgnoredWhileAnotherInputProcessStillMutes() {
        XCTAssertFalse(MeetingDeviceMonitor.hasOtherInputProcess([42], ownPID: 42))
        XCTAssertTrue(MeetingDeviceMonitor.hasOtherInputProcess([42, 73], ownPID: 42))
        let name = "VoiceMeetingFixture.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        var applied: [Bool] = []
        let meeting = MeetingAutoMute(defaults: defaults, apply: { applied.append($0) })
        meeting.update(MeetingSignals(microphone: MeetingDeviceMonitor.hasOtherInputProcess([42], ownPID: 42)))
        XCTAssertFalse(meeting.isMuted); XCTAssertTrue(applied.isEmpty)
        meeting.update(MeetingSignals(microphone: MeetingDeviceMonitor.hasOtherInputProcess([42, 73], ownPID: 42)))
        XCTAssertEqual(applied, [true])
    }
    @MainActor
    func testSignalTogglesAndCalendarPermissionOnlyAfterOptIn() async {
        let name = "VoiceMeetingFixture.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let meeting = MeetingAutoMute(defaults: defaults, apply: { _ in })
        var requests = 0
        meeting.calendarChanged = { enabled in if enabled { requests += 1 }; return true }
        XCTAssertEqual(requests, 0)
        meeting.microphoneEnabled = false; meeting.cameraEnabled = false
        meeting.update(MeetingSignals(microphone: true, camera: true, calendar: true)); XCTAssertFalse(meeting.isMuted)
        await meeting.setCalendarEnabled(true); XCTAssertEqual(requests, 1); XCTAssertTrue(meeting.isMuted)
        meeting.enabled = false; XCTAssertFalse(meeting.isMuted)
    }
    @MainActor
    func testCalendarOptOutWinsOverPendingPermissionRequest() async {
        let name = "VoiceMeetingFixture.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let meeting = MeetingAutoMute(defaults: defaults, apply: { _ in })
        var permission: CheckedContinuation<Bool, Never>?
        meeting.calendarChanged = { enabled in
            if !enabled { return true }
            return await withCheckedContinuation { permission = $0 }
        }
        let enable = Task { await meeting.setCalendarEnabled(true) }
        await drain { permission != nil }
        await meeting.setCalendarEnabled(false)
        permission?.resume(returning: true)
        await enable.value
        XCTAssertFalse(meeting.calendarEnabled); XCTAssertNil(meeting.calendarNotice)
        XCTAssertFalse(defaults.bool(forKey: "meeting.calendar"))
    }

    func testMeetingTranscriptKeepsFullLineAndMarkerWithoutAudio() async throws {
        let queue = AudioQueueActor(meetingTranscript: { _ in })
        let broadcaster = MeetingFixtureBroadcaster(); await queue.setBroadcaster(broadcaster)
        let entry = AudioEntry(id: "meeting-fixture", text: "preview", voiceId: "kokoro", voiceLabel: "Pulsar", createdAt: Date(), channel: nil,
            priority: false, fullText: "The full muted fixture line.", isReplay: false, audioURL: nil)
        await queue.recordMeetingMuted(entry); await queue.recordMeetingMuted(entry)
        let history = await queue.historyItems(limit: 10)
        XCTAssertEqual(history.count, 1); XCTAssertEqual(history.first?.text, entry.fullText)
        XCTAssertEqual(history.first?.status, "muted (meeting)")
        let events = await broadcaster.events
        XCTAssertEqual(events.count, 1); XCTAssertTrue(events[0].contains("muted (meeting)"))
    }
    func testWebReplyWaitsForReviewSendAndCompleteReplyAndEmitsOnce() {
        let start = Date(timeIntervalSince1970: 100)
        let baseline = WebVoiceReply.Snapshot(users: ["Earlier message"], assistants: ["Earlier reply"])
        var watch = WebVoiceReply(text: "Voice fixture", baseline: baseline)
        let unsent = WebVoiceReply.Snapshot(users: baseline.users, assistants: baseline.assistants + ["Unrelated reply"])
        XCTAssertNil(watch.update(unsent, now: start))
        let streaming = WebVoiceReply.Snapshot(users: baseline.users + ["Voice fixture"], assistants: baseline.assistants + ["Reply."], responding: true)
        XCTAssertNil(watch.update(streaming, now: start))
        XCTAssertNil(watch.update(streaming, now: start + 10))
        let finished = WebVoiceReply.Snapshot(users: streaming.users, assistants: streaming.assistants)
        XCTAssertNil(watch.update(finished, now: start + 11))
        XCTAssertNil(watch.update(finished, now: start + 13))
        XCTAssertEqual(watch.update(finished, now: start + 14), "Reply.")
        XCTAssertNil(watch.update(finished, now: start + 20))
    }

    @MainActor
    func testMutedTranscriptSurvivesReloadAndKeepsLatestMarker() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("speech.jsonl")
        let rows: [[String: Any]] = [
            ["id": "fixture", "text": "Full fixture reply", "ts": "2026-01-01T00:00:00Z"],
            ["id": "fixture", "text": "Full fixture reply", "ts": "2026-01-01T00:00:01Z", "status": "muted (meeting)"]
        ]
        var data = Data()
        for row in rows { data.append(try JSONSerialization.data(withJSONObject: row)); data.append(10) }
        try data.write(to: log)
        let history = SpokenHistory.read(from: log)
        XCTAssertEqual(history.count, 1); XCTAssertEqual(history.first?.status, "muted (meeting)")
        let playback = PlaybackState(spokenHistoryURL: log)
        await playback.loadSpokenHistory(from: log)
        XCTAssertEqual(playback.recentLines.first?.text, "Full fixture reply")
        XCTAssertEqual(playback.recentLines.first?.status, "muted (meeting)")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["speech.jsonl"])
    }

    func testMeetingGateDoesNotPersistOrOverwriteManualMute() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = PulsarConfig(storageRoot: root)
        try config.set("PULSAR_MUTED", value: "1")
        let before = try Data(contentsOf: config.configPath)
        config.setMeetingMuted(true); config.setMeetingMuted(false)
        XCTAssertTrue(config.isMuted); XCTAssertFalse(config.isMeetingMuted)
        XCTAssertEqual(try Data(contentsOf: config.configPath), before)
        try config.set("PULSAR_MUTED", value: "0")
        config.setMeetingMuted(true); XCTAssertTrue(config.isMuted)
        config.setMeetingMuted(false); XCTAssertFalse(config.isMuted)
    }
    func testCaptureSourceHasNoAudioPersistenceServerFallbackOrFocusSideEffects() throws {
        let source = try String(contentsOf: package.appendingPathComponent("Sources/Chat/OnDeviceSpeechRecognizer.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("request.requiresOnDeviceRecognition = true"))
        XCTAssertTrue(source.contains("recognizer.supportsOnDeviceRecognition"))
        for forbidden in ["AVAudioFile", "AVAudioRecorder", "SFSpeechURLRecognitionRequest", "URLSession", ".write(", "FileHandle", "FileManager"] {
            XCTAssertFalse(source.contains(forbidden), forbidden)
        }
        let web = try String(contentsOf: package.appendingPathComponent("Sources/CommandCentre/ChiefOfStaffPanel.swift"), encoding: .utf8)
        let voice = try XCTUnwrap(web.components(separatedBy: "func stageVoiceText").last?.components(separatedBy: "func accept").first)
        XCTAssertTrue(voice.contains("OrchestratorComposer.voiceInsertion(payload)"))
        for forbidden in [".dispatch(", "makeFirstResponder", "NSPasteboard", "activate(", "orderFront", "sendAction"] { XCTAssertFalse(voice.contains(forbidden), forbidden) }
        let harness = try String(contentsOf: package.appendingPathComponent("Tests/DroneLifecycleTests.swift"), encoding: .utf8)
        XCTAssertFalse(harness.contains("unsetenv(\"PULSAR_STORAGE\")"))
    }
}
