import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor
private final class HotkeyFixture: DictationHotkeyRegistering {
    var onEvent: ((DictationAction, Bool) -> Void)?
    var registered: [DictationAction: DictationShortcut] = [:]
    var registerCalls = 0, unregisterCalls = 0
    var refuse: Set<DictationShortcut> = []
    func register(_ action: DictationAction, shortcut: DictationShortcut) -> Bool {
        registerCalls += 1
        guard !refuse.contains(shortcut) else { registered[action] = nil; return false }
        registered[action] = shortcut; return true
    }
    func unregister(_ action: DictationAction) { unregisterCalls += 1; registered[action] = nil }
    func fire(_ action: DictationAction, _ pressed: Bool) { onEvent?(action, pressed) }
}

@MainActor
private final class InserterFixture: TextInserting {
    var inserted: [(String, Bool)] = []
    var notice: String?
    func insert(_ text: String, pressReturn: Bool) -> String? { inserted.append((text, pressReturn)); return notice }
}

@MainActor
private final class TrustFixture: AccessibilityTrusting {
    var isTrusted = false
    var requests = 0
    func requestTrust() { requests += 1; isTrusted = true }
    func openSettings() {}
}

@MainActor
private final class RecognizerFixture: PushToTalkRecognizing {
    var failureOccurred: ((Error) -> Void)?
    var inputLevelChanged: ((Float) -> Void)?
    var transcript = "hello from dictation"
    var starts = 0
    func start() async throws { starts += 1 }
    func finish() async throws -> String { transcript }
    func cancel() {}
}

@MainActor
private final class StreamFixture: TranscriptStreaming {
    var transcriptChanged: ((String, Bool) -> Void)?
    var inputLevelChanged: ((Float) -> Void)?
    var starts = 0, stops = 0
    func start() async throws { starts += 1 }
    func stop() { stops += 1 }
    func say(_ text: String, ended: Bool = false) { transcriptChanged?(text, ended) }
}

@MainActor
final class OrbitDictationTests: XCTestCase {
    private var defaults: UserDefaults!
    private var hotkeys: HotkeyFixture!
    private var inserter: InserterFixture!
    private var trust: TrustFixture!
    private var permissions: VoicePermissionFixture!
    private var recognizers: [RecognizerFixture] = []
    private var streams: [StreamFixture] = []
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        defaults = TestDefaults.suite("OrbitDictationTests." + UUID().uuidString)!
        hotkeys = HotkeyFixture(); inserter = InserterFixture(); trust = TrustFixture()
        permissions = VoicePermissionFixture()
        permissions.microphone = .notDetermined; permissions.speech = .notDetermined
        recognizers = []; streams = []
    }

    private func make() -> DictationService {
        DictationService(defaults: defaults, hotkeys: hotkeys, inserter: inserter, permissions: permissions, accessibility: trust,
            makeRecognizer: { [unowned self] in let r = RecognizerFixture(); self.recognizers.append(r); return r },
            makeStream: { [unowned self] in let s = StreamFixture(); self.streams.append(s); return s },
            now: { [unowned self] in self.clock }, runsTicker: false)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(1)
        while !condition(), Date() < deadline { try await SafeSleep.sleep(.milliseconds(1)) }
        XCTAssertTrue(condition())
    }

    // MARK: Off by default

    func testOffByDefaultMeansNoMicrophoneNoPermissionPromptsAndNoShortcuts() {
        let service = make()
        XCTAssertFalse(service.enabled)
        service.apply()
        XCTAssertTrue(hotkeys.registered.isEmpty)
        XCTAssertEqual(hotkeys.registerCalls, 0)
        for action in DictationAction.allCases { hotkeys.fire(action, true); hotkeys.fire(action, false) }
        service.armHandsFree(); service.toggleHandsFree()
        XCTAssertEqual(service.handsFree, .off)
        XCTAssertFalse(service.hasCreatedRecognizer)
        XCTAssertTrue(recognizers.isEmpty); XCTAssertTrue(streams.isEmpty)
        XCTAssertEqual(permissions.microphoneRequests, 0); XCTAssertEqual(permissions.speechRequests, 0)
        XCTAssertEqual(trust.requests, 0)
        XCTAssertNil(service.status)
        XCTAssertFalse(service.isListening)
    }

    func testSwitchingOnAsksForPermissionsOnceAndRegistersShortcuts() async {
        let service = make()
        defaults.set(true, forKey: DictationSettings.enabledKey)
        await service.switchedOn()
        XCTAssertEqual(permissions.microphoneRequests, 1); XCTAssertEqual(permissions.speechRequests, 1)
        XCTAssertEqual(trust.requests, 1)
        XCTAssertEqual(hotkeys.registered, [.hold: .controlOptionSpace, .toggle: .controlOptionD])
        XCTAssertEqual(service.registered, [.hold, .toggle])
        XCTAssertFalse(service.hasCreatedRecognizer, "the microphone opens on first use, not on switch-on")
    }

    // MARK: Shortcut registration

    func testShortcutsRegisterAndUnregisterWithSettings() {
        let service = make()
        defaults.set(true, forKey: DictationSettings.enabledKey)
        service.apply()
        XCTAssertEqual(Set(hotkeys.registered.keys), [.hold, .toggle])

        defaults.set(true, forKey: DictationSettings.handsFreeEnabledKey); service.apply()
        XCTAssertEqual(hotkeys.registered[.handsFree], .controlOptionH)

        defaults.set(DictationShortcut.f6.rawValue, forKey: DictationSettings.shortcutKey(.hold)); service.apply()
        XCTAssertEqual(hotkeys.registered[.hold], .f6)

        defaults.set(DictationShortcut.off.rawValue, forKey: DictationSettings.shortcutKey(.toggle)); service.apply()
        XCTAssertNil(hotkeys.registered[.toggle]); XCTAssertFalse(service.registered.contains(.toggle))

        defaults.set(false, forKey: DictationSettings.handsFreeEnabledKey); service.apply()
        XCTAssertNil(hotkeys.registered[.handsFree])

        defaults.set(false, forKey: DictationSettings.enabledKey); service.apply()
        XCTAssertTrue(hotkeys.registered.isEmpty); XCTAssertTrue(service.registered.isEmpty)
        XCTAssertGreaterThan(hotkeys.unregisterCalls, 0)
    }

    func testRefusedShortcutShowsAnErrorAndIsNotRegistered() {
        let service = make()
        hotkeys.refuse = [.controlOptionSpace]
        defaults.set(true, forKey: DictationSettings.enabledKey); service.apply()
        XCTAssertFalse(service.registered.contains(.hold))
        XCTAssertEqual(service.shortcutErrors[.hold], "Control + Option + Space is taken by another app or shortcut. Choose another.")
    }

    // MARK: Transcript insertion with a stubbed engine

    func testHoldToTalkTypesTheTranscriptIntoTheFrontmostApp() async throws {
        let service = make()
        permissions.microphone = .granted; permissions.speech = .granted
        defaults.set(true, forKey: DictationSettings.enabledKey); service.apply()
        hotkeys.fire(.hold, true)
        try await waitFor { service.talkState == .listening }
        XCTAssertTrue(service.isListening)
        XCTAssertEqual(service.status?.title, "Orbit Dictation: listening")
        hotkeys.fire(.hold, false)
        try await waitFor { service.talkState == .idle }
        XCTAssertEqual(inserter.inserted.map(\.0), ["hello from dictation"])
        XCTAssertEqual(inserter.inserted.first?.1, false)
        XCTAssertEqual(service.lastInserted, "hello from dictation")
    }

    func testToggleStartsOnFirstPressAndInsertsOnSecond() async throws {
        let service = make()
        permissions.microphone = .granted; permissions.speech = .granted
        defaults.set(true, forKey: DictationSettings.enabledKey); service.apply()
        hotkeys.fire(.toggle, true); hotkeys.fire(.toggle, false)
        try await waitFor { service.talkState == .listening }
        hotkeys.fire(.toggle, true); hotkeys.fire(.toggle, false)
        try await waitFor { service.talkState == .idle }
        XCTAssertEqual(inserter.inserted.map(\.0), ["hello from dictation"])
    }

    func testInsertionNoticeSurfacesWhenAccessibilityIsMissing() {
        let service = make()
        inserter.notice = "needs Accessibility"
        XCTAssertEqual(service.deliver("text", pressReturn: false), "needs Accessibility")
        XCTAssertNil(service.lastInserted)
    }

    // MARK: Hands-free prompting

    func testHandsFreeNeedsItsOwnSettingAndPermissions() {
        let service = make()
        defaults.set(true, forKey: DictationSettings.enabledKey); service.apply()
        service.armHandsFree()
        XCTAssertEqual(service.handsFree, .off, "off until its own setting is on")
        defaults.set(true, forKey: DictationSettings.handsFreeEnabledKey); service.apply()
        service.armHandsFree()
        XCTAssertEqual(service.handsFree, .off, "no microphone grant yet")
        XCTAssertTrue(streams.isEmpty)
    }

    func testHandsFreeWakePhraseCaptureAndPauseInsert() async throws {
        let service = make()
        permissions.microphone = .granted; permissions.speech = .granted
        defaults.set(true, forKey: DictationSettings.enabledKey); defaults.set(true, forKey: DictationSettings.handsFreeEnabledKey)
        service.apply()
        hotkeys.fire(.handsFree, true); hotkeys.fire(.handsFree, false)
        XCTAssertEqual(service.handsFree, .waiting)
        XCTAssertTrue(service.isListening)
        XCTAssertEqual(service.status?.title, "Hands-free prompting is on")
        try await waitFor { self.streams.first?.starts == 1 }
        let stream = try XCTUnwrap(streams.first)

        stream.say("this is just talking in the room")
        XCTAssertEqual(service.handsFree, .waiting); XCTAssertTrue(inserter.inserted.isEmpty)

        stream.say("this is just talking in the room Orbit start")
        XCTAssertEqual(service.handsFree, .capturing)
        stream.say("this is just talking in the room Orbit start fix the failing test")
        XCTAssertEqual(service.partial, "Fix the failing test")
        XCTAssertEqual(service.status?.title, "Hands-free prompting: listening")

        clock.addTimeInterval(1); service.tick()
        XCTAssertTrue(inserter.inserted.isEmpty, "still within the pause")
        clock.addTimeInterval(1.5); service.tick()
        XCTAssertEqual(inserter.inserted.map(\.0), ["Fix the failing test"])
        XCTAssertEqual(inserter.inserted.first?.1, false)
        XCTAssertEqual(service.handsFree, .waiting)
        XCTAssertGreaterThanOrEqual(stream.stops, 1, "a fresh recognition task so the wake phrase cannot fire twice")

        hotkeys.fire(.handsFree, true)
        XCTAssertEqual(service.handsFree, .off)
        XCTAssertFalse(service.isListening)
    }

    func testHandsFreeSendPhrasePressesReturnAndCancelDrops() async throws {
        let service = make()
        permissions.microphone = .granted; permissions.speech = .granted
        defaults.set(true, forKey: DictationSettings.enabledKey); defaults.set(true, forKey: DictationSettings.handsFreeEnabledKey)
        service.apply(); service.armHandsFree()
        try await waitFor { self.streams.first?.starts == 1 }
        let stream = try XCTUnwrap(streams.first)
        stream.say("Orbit start summarise the build log Orbit send")
        XCTAssertEqual(inserter.inserted.map(\.0), ["Summarise the build log"])
        XCTAssertEqual(inserter.inserted.first?.1, true)
        stream.say("Orbit start never mind Orbit cancel")
        XCTAssertEqual(inserter.inserted.count, 1)
        XCTAssertEqual(service.handsFree, .waiting)
    }

    func testHandsFreeTurnsOffWhenDictationIsSwitchedOffAndAfterIdle() async throws {
        let service = make()
        permissions.microphone = .granted; permissions.speech = .granted
        defaults.set(true, forKey: DictationSettings.enabledKey); defaults.set(true, forKey: DictationSettings.handsFreeEnabledKey)
        service.apply(); service.armHandsFree()
        clock.addTimeInterval(15 * 60); service.tick()
        XCTAssertEqual(service.handsFree, .off)
        service.armHandsFree(); XCTAssertEqual(service.handsFree, .waiting)
        defaults.set(false, forKey: DictationSettings.enabledKey); service.apply()
        XCTAssertEqual(service.handsFree, .off)
        XCTAssertTrue(hotkeys.registered.isEmpty)
    }

    // MARK: Session logic

    func testSessionCarriesSpeechAcrossRecognitionTasksAndStopPhrase() {
        var session = HandsFreeSession()
        let t = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(session.ingest("Orbit, start. Write a", ended: false, now: t), .started)
        XCTAssertEqual(session.ingest("Orbit, start. Write a release note", ended: true, now: t), .none)
        XCTAssertEqual(session.ingest("for version two. Orbit stop.", ended: false, now: t),
                       .deliver("Write a release note for version two.", send: false))
        XCTAssertEqual(session.phase, .waiting)
    }

    func testSessionIgnoresOrbitWithoutStartAndTimesOutWhenNothingIsSaid() {
        var session = HandsFreeSession()
        let t = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(session.ingest("I love the Orbit app", ended: false, now: t), .none)
        XCTAssertEqual(session.phase, .waiting)
        XCTAssertEqual(session.ingest("I love the Orbit app Orbit start", ended: false, now: t), .started)
        XCTAssertEqual(session.tick(now: t.addingTimeInterval(5), sendsOnPause: false), .none)
        XCTAssertEqual(session.tick(now: t.addingTimeInterval(9), sendsOnPause: false), .cancelled)
    }

    func testNoUserVisibleCometNameInDictation() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Dictation")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            for line in lines where line.contains("Comet") {
                XCTAssertTrue(line.trimmingCharacters(in: .whitespaces).hasPrefix("//"), "\(file.lastPathComponent): \(line)")
            }
        }
    }

    // MARK: Settings renders offscreen

    func testDictationSettingsRendersOffscreen() throws {
        defaults.set(true, forKey: DictationSettings.enabledKey); defaults.set(true, forKey: DictationSettings.handsFreeEnabledKey)
        let service = make(); service.apply()
        let host = NSHostingView(rootView: DictationSettingsView(service: service).frame(width: 728, height: 620))
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 728, height: 620), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 10_000)
        if let path = ProcessInfo.processInfo.environment["DICTATION_SETTINGS_SHOT"] { try png.write(to: URL(fileURLWithPath: path)) }
        window.close()
    }
}
