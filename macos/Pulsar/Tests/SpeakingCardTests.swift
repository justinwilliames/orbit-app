import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor
final class SpeakingCardTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)
    private func line(_ id: String, _ text: String = "The cards finally breathe.", category: String = "nebula") -> SpeakingCardModel.Line {
        SpeakingCardModel.Line(id: id, category: category, text: text, sessionName: "Speaking card")
    }
    private let background = SpeakingCardModel.Conditions(enabled: true, appFrontmost: false, muted: false)

    func testShowsWhileSpeakingInTheBackgroundAndLingersThenHides() {
        let model = SpeakingCardModel()
        XCTAssertEqual(model.update(playing: nil, conditions: background, now: start), .hidden)
        XCTAssertEqual(model.update(playing: line("a"), conditions: background, now: start), .speaking)
        XCTAssertEqual(model.line?.id, "a")
        XCTAssertEqual(model.update(playing: nil, conditions: background, now: start.addingTimeInterval(2)), .lingering)
        XCTAssertEqual(model.update(playing: nil, conditions: background, now: start.addingTimeInterval(5)), .lingering)
        XCTAssertEqual(model.update(playing: nil, conditions: background,
                                    now: start.addingTimeInterval(2 + SpeakingCardModel.lingerSeconds)), .hidden)
    }

    func testNeverShowsWhileOrbitIsFrontmost() {
        let model = SpeakingCardModel()
        var front = background; front.appFrontmost = true
        XCTAssertEqual(model.update(playing: line("a"), conditions: front, now: start), .hidden)
        // Orbit goes to the background mid-line: the card appears for the line still playing.
        XCTAssertEqual(model.update(playing: line("a"), conditions: background, now: start), .speaking)
        // Orbit comes to the front: the card goes at once, with no linger.
        XCTAssertEqual(model.update(playing: line("a"), conditions: front, now: start), .hidden)
        XCTAssertNil(model.lingerDeadline)
        // A line that ended while Orbit was in front never shows afterwards.
        XCTAssertEqual(model.update(playing: nil, conditions: front, now: start), .hidden)
        XCTAssertEqual(model.update(playing: nil, conditions: background, now: start), .hidden)
    }

    func testNeverShowsWhenMutedOrTurnedOff() {
        let model = SpeakingCardModel()
        var muted = background; muted.muted = true
        XCTAssertEqual(model.update(playing: line("a"), conditions: muted, now: start), .hidden)
        var off = background; off.enabled = false
        XCTAssertEqual(model.update(playing: line("a"), conditions: off, now: start), .hidden)
        // A meeting starting while the card lingers hides it straight away.
        XCTAssertEqual(model.update(playing: line("b"), conditions: background, now: start), .speaking)
        XCTAssertEqual(model.update(playing: nil, conditions: background, now: start), .lingering)
        XCTAssertEqual(model.update(playing: nil, conditions: muted, now: start), .hidden)
    }

    func testBackToBackLinesReplaceTheCard() {
        let model = SpeakingCardModel()
        model.update(playing: line("a", "First."), conditions: background, now: start)
        XCTAssertEqual(model.update(playing: line("b", "Second.", category: "nova"), conditions: background, now: start), .speaking)
        XCTAssertEqual(model.line?.text, "Second.")
        XCTAssertEqual(model.line?.category, "nova")
        // A line arriving during the linger replaces it and cancels the countdown.
        model.update(playing: nil, conditions: background, now: start)
        XCTAssertEqual(model.update(playing: line("c", "Third."), conditions: background, now: start.addingTimeInterval(1)), .speaking)
        XCTAssertNil(model.lingerDeadline)
        XCTAssertEqual(model.line?.id, "c")
    }

    func testDismissHidesTheLineUntilTheNextOne() {
        let model = SpeakingCardModel()
        model.update(playing: line("a"), conditions: background, now: start)
        model.dismiss()
        XCTAssertEqual(model.phase, .hidden)
        XCTAssertEqual(model.update(playing: line("a"), conditions: background, now: start), .hidden)
        XCTAssertEqual(model.update(playing: nil, conditions: background, now: start), .hidden)
        XCTAssertEqual(model.update(playing: line("b"), conditions: background, now: start), .speaking)
    }

    // The controller shows a real panel from real playback events, and never while Orbit is in front.
    func testControllerShowsAndHidesThePanelFromPlayback() throws {
        let playback = PlaybackState()
        var conditions = background
        var window: OffscreenTestWindow?
        let controller = SpeakingCardController(playback: playback, lipSync: LipSyncEngine(), portraitManager: PortraitManager(),
            makeWindow: {
                let made = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 360, height: 96),
                                               styleMask: [.borderless], backing: .buffered, defer: false)
                window = made
                return made
            },
            conditions: { conditions }, reduceMotion: { true }, open: {})
        func event(_ json: [String: Any]) throws -> VoiceActiveEvent {
            try JSONDecoder().decode(VoiceActiveEvent.self, from: JSONSerialization.data(withJSONObject: json))
        }
        try playback.updateFromVoiceActive(event(["id": "1", "type": "speak", "text": "Dark mode's sorted.",
                                                  "duration": 2, "agent": "nebula", "session": "Speaking card"]))
        controller.refresh()
        XCTAssertEqual(controller.model.phase, .speaking)
        XCTAssertEqual(window?.isVisible, true)
        XCTAssertEqual(controller.model.line?.category, "nebula")
        XCTAssertNotNil(window?.contentView)

        conditions.appFrontmost = true
        controller.refresh()
        XCTAssertEqual(window?.isVisible, false)
        XCTAssertNil(window?.contentView, "the hidden card keeps no view rendering")

        conditions.appFrontmost = false
        controller.refresh()
        XCTAssertEqual(window?.isVisible, true)

        // A muted line never replaces the card's line, and muting hides the card.
        try playback.updateFromVoiceActive(event(["id": "2", "type": "speak", "text": "Muted.", "duration": 1, "muted": true]))
        controller.refresh()
        XCTAssertEqual(controller.model.line?.id, "1")
        conditions.muted = true
        controller.refresh()
        XCTAssertEqual(window?.isVisible, false)

        // Dismissed lines stay away; playback ending leaves nothing on screen.
        conditions.muted = false
        controller.dismiss()
        controller.refresh()
        XCTAssertEqual(window?.isVisible, false)
        try playback.updateFromVoiceActive(event(["id": "1", "type": "ended"]))
        controller.refresh()
        XCTAssertEqual(window?.isVisible, false)
    }

    func testSettingDefaultsOn() {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: SpeakingCardModel.enabledKey)
        defer { defaults.set(saved, forKey: SpeakingCardModel.enabledKey) }
        defaults.removeObject(forKey: SpeakingCardModel.enabledKey)
        XCTAssertTrue(SpeakingCardController.liveConditions().enabled)
        defaults.set(false, forKey: SpeakingCardModel.enabledKey)
        XCTAssertFalse(SpeakingCardController.liveConditions().enabled)
    }

    /// Writes light and dark renders of the card when SPEAKING_CARD_SNAPSHOT_DIR is set.
    func testRendersCardInLightAndDark() throws {
        let playback = PlaybackState()
        let event = try JSONDecoder().decode(VoiceActiveEvent.self, from: JSONSerialization.data(withJSONObject: [
            "id": "snap", "type": "speak", "duration": 6, "offset": 2.2, "agent": "nebula", "session": "Speaking card", "queued": 1,
            "text": "The card's drawn: face, name, role and the words arriving one by one while Orbit sits in the background."]))
        playback.updateFromVoiceActive(event)
        let model = SpeakingCardModel()
        model.update(playing: SpeakingCardModel.Line(id: "snap", category: "nebula", text: playback.currentText ?? "",
                                                     sessionName: "Speaking card", queued: 1),
                     conditions: background, now: start)
        for dark in [false, true] {
            let host = NSHostingView(rootView: SpeakingCardView(model: model, playback: playback, lipSync: LipSyncEngine(),
                portraitManager: PortraitManager(), open: {}, dismiss: {}))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let size = host.fittingSize
            XCTAssertEqual(size.width, SpeakingCardView.width, accuracy: 1)
            XCTAssertGreaterThan(size.height, 60)
            guard let directory = ProcessInfo.processInfo.environment["SPEAKING_CARD_SNAPSHOT_DIR"] else { continue }
            let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                                             backing: .buffered, defer: false)
            window.appearance = host.appearance
            window.contentView = host
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("speaking-card-\(dark ? "dark" : "light").png"))
        }
    }

    private func event(_ json: [String: Any]) throws -> VoiceActiveEvent {
        try JSONDecoder().decode(VoiceActiveEvent.self, from: JSONSerialization.data(withJSONObject: json))
    }
    private func stamp(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

    /// A controller on the real panel, as the app builds it, with Orbit in the background.
    private func liveController(_ playback: PlaybackState, now: @escaping @MainActor () -> Date = { Date() })
        -> (SpeakingCardController, () -> NSWindow?) {
        var made: NSWindow?
        let controller = SpeakingCardController(playback: playback, lipSync: LipSyncEngine(), portraitManager: PortraitManager(),
            makeWindow: { let panel = SpeakingCardPanel.make(); made = panel; return panel },
            conditions: { SpeakingCardModel.Conditions(enabled: true, appFrontmost: false, muted: false) },
            now: now, reduceMotion: { true }, open: {})
        return (controller, { made })
    }

    // 8 Dec 2026: the first card after each launch went on screen at 0 by 0 points, because a new
    // panel's hosting view reported a fitting size of zero. Every relaunch hid one line's card.
    func testBackgroundLineShowsAFullSizeCardOnANewPanel() throws {
        let playback = PlaybackState()
        let (controller, window) = liveController(playback)
        defer { controller.stop() }
        try playback.updateFromVoiceActive(event(["id": "bg1", "type": "speak", "text": "Card check from the background.",
                                                  "duration": 2, "agent": "nebula"]))
        controller.refresh()
        let panel = try XCTUnwrap(window())
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.frame.width, SpeakingCardView.width, accuracy: 1)
        XCTAssertGreaterThanOrEqual(panel.frame.height, SpeakingCardView.faceSize)
        XCTAssertEqual(panel.alphaValue, 1)
        // Every Space, full-screen apps, and Orbit in the background.
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertGreaterThanOrEqual(panel.level.rawValue, NSWindow.Level.floating.rawValue)
        XCTAssertFalse(panel.canBecomeKey)
    }

    func testTwoLinesInTheSameSecondBothShowInTurn() throws {
        let playback = PlaybackState()
        let clock = Date()
        let (controller, window) = liveController(playback, now: { clock })
        defer { controller.stop() }
        let ts = stamp(clock)
        try playback.updateFromVoiceActive(event(["id": "s1", "type": "speak", "text": "First of two.", "duration": 1,
                                                  "agent": "vector", "queued": 1, "ts": ts]))
        controller.refresh()
        XCTAssertEqual(controller.model.line?.id, "s1")
        let firstHeight = try XCTUnwrap(window()).frame.height
        // The queued note makes the card taller; it re-measures rather than clipping the line.
        XCTAssertGreaterThanOrEqual(firstHeight, SpeakingCardView.faceSize)
        try playback.updateFromVoiceActive(event(["id": "s1", "type": "ended", "queued": 1]))
        try playback.updateFromVoiceActive(event(["id": "s2", "type": "speak", "text": "Second, same second.", "duration": 1,
                                                  "agent": "nebula", "ts": ts]))
        controller.refresh()
        XCTAssertEqual(controller.model.line?.id, "s2")
        XCTAssertEqual(controller.model.line?.category, "nebula")
        XCTAssertEqual(window()?.isVisible, true)
    }

    func testALineThatStartsAndEndsBeforeARefreshStillShows() throws {
        let playback = PlaybackState()
        let clock = Date()
        let (controller, window) = liveController(playback, now: { clock })
        defer { controller.stop() }
        try playback.updateFromVoiceActive(event(["id": "q1", "type": "speak", "text": "Quick one.", "duration": 0.4,
                                                  "agent": "vector", "ts": stamp(clock)]))
        try playback.updateFromVoiceActive(event(["id": "q1", "type": "ended"]))
        controller.refresh()
        XCTAssertEqual(controller.model.phase, .lingering)
        XCTAssertEqual(controller.model.line?.text, "Quick one.")
        XCTAssertEqual(window()?.isVisible, true)
        // A line from before launch is not replayed as a card.
        let stale = PlaybackState()
        let (later, laterWindow) = liveController(stale, now: { clock })
        defer { later.stop() }
        try stale.updateFromVoiceActive(event(["id": "old", "type": "speak", "text": "Old line.", "duration": 1,
                                               "ts": stamp(clock.addingTimeInterval(-60))]))
        try stale.updateFromVoiceActive(event(["id": "old", "type": "ended"]))
        later.refresh()
        XCTAssertEqual(later.model.phase, .hidden)
        XCTAssertNil(laterWindow())
    }

    /// The card's face comes from the bundled cast, not from the live map, so a drone whose
    /// session is not on the map yet still has its own face, name and role.
    func testEveryDroneResolvesItsFaceFromTheCastWithoutTheMap() throws {
        for category in DroneRegistry.categories {
            let playback = PlaybackState()
            try playback.updateFromVoiceActive(event(["id": "f-\(category)", "type": "speak", "text": "Face check.",
                                                      "duration": 1, "agent": category]))
            XCTAssertEqual(playback.currentAgentCategory, category)
            let drone = DroneRegistry.speaker(for: category)
            XCTAssertEqual(drone.category, category)
            XCTAssertNotNil(SharedFaceImageCache.shared.image(named: drone.portraitAsset), category)
        }
    }

    func testTheCardNeverShowsEmpty() throws {
        let playback = PlaybackState()
        let (controller, window) = liveController(playback)
        defer { controller.stop() }
        try playback.updateFromVoiceActive(event(["id": "e1", "type": "speak", "text": "", "duration": 1, "agent": "nova"]))
        controller.refresh()
        XCTAssertEqual(controller.model.phase, .hidden)
        XCTAssertNil(window())
        // Every drone's card measures to a full card: face height, full width.
        for category in DroneRegistry.categories {
            let model = SpeakingCardModel()
            model.update(playing: line("m-\(category)", "Short.", category: category), conditions: background, now: start)
            let size = SpeakingCardController.measure(SpeakingCardView(model: model, playback: PlaybackState(),
                lipSync: LipSyncEngine(), portraitManager: PortraitManager(), open: {}, dismiss: {}))
            XCTAssertEqual(size.width, SpeakingCardView.width, accuracy: 1, category)
            XCTAssertGreaterThanOrEqual(size.height, SpeakingCardView.faceSize, category)
        }
    }

    func testLoopbackEventsReconnectWithinASecond() {
        XCTAssertEqual(SSEClient.maxBackoff(for: URL(string: "http://127.0.0.1:7865/events")!), 1)
        XCTAssertEqual(SSEClient.maxBackoff(for: URL(string: "https://example.com/events")!), 30)
    }
}
