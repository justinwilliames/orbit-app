import AppKit
import XCTest
@testable import Pulsar

/// The speaking card's x, quitting mid-line, and the card while Orbit's window is minimised.
@MainActor
final class VoiceCloseAndQuitTests: XCTestCase {
    override func tearDown() {
        KokoroVoiceClient.resetTerminationForTesting()
        super.tearDown()
    }

    /// Quitting waits for the line being synthesised, so exit() never frees MLX's Metal
    /// state under a running eval (the 8 Dec 2026 crash).
    func testQuitWaitsForInFlightSynthesisBeforeReturning() {
        let started = DispatchSemaphore(value: 0)
        let finished = Locked(false)
        KokoroVoiceClient.enqueueSynthesisForTesting {
            started.signal()
            Thread.sleep(forTimeInterval: 0.4) // stands in for KPipeline.synthesize
            finished.set(true)
        }
        XCTAssertEqual(started.wait(timeout: .now() + 10), .success, "the synthesis slot ran")
        XCTAssertTrue(KokoroVoiceClient.quiesceForTermination(timeout: 5))
        XCTAssertTrue(finished.value, "quiesce returned while the synthesis was still running")
        XCTAssertTrue(KokoroVoiceClient.isTerminating, "no later line may load or free the model")
    }

    func testQuitReportsATimeoutInsteadOfReturningMidSynthesis() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        KokoroVoiceClient.enqueueSynthesisForTesting {
            started.signal()
            _ = release.wait(timeout: .now() + 5)
        }
        XCTAssertEqual(started.wait(timeout: .now() + 10), .success)
        XCTAssertFalse(KokoroVoiceClient.quiesceForTermination(timeout: 0.2),
                       "a synthesis still running must be reported, so the app exits without C++ teardown")
        release.signal()
        XCTAssertTrue(KokoroVoiceClient.quiesceForTermination(timeout: 5))
    }

    /// The x stops the line that is speaking and closes the card.
    func testCloseStopsTheSpeakingLineAndHidesTheCard() throws {
        let playback = PlaybackState()
        var stops = 0
        var window: OffscreenTestWindow?
        let controller = SpeakingCardController(playback: playback, lipSync: LipSyncEngine(), portraitManager: PortraitManager(),
            makeWindow: {
                let made = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 360, height: 96),
                                               styleMask: [.borderless], backing: .buffered, defer: false)
                window = made
                return made
            },
            conditions: { SpeakingCardModel.Conditions(enabled: true, appFrontmost: false, muted: false) },
            reduceMotion: { true }, open: {}, stopSpeech: { stops += 1 })
        try playback.updateFromVoiceActive(JSONDecoder().decode(VoiceActiveEvent.self, from: JSONSerialization.data(
            withJSONObject: ["id": "1", "type": "speak", "text": "Built it.", "duration": 2, "agent": "nova"])))
        controller.refresh()
        XCTAssertEqual(window?.isVisible, true)

        controller.dismiss()
        XCTAssertEqual(stops, 1, "the x stops the speaking line")
        XCTAssertEqual(window?.isVisible, false, "the x closes the card")
        XCTAssertEqual(controller.model.phase, .hidden)
    }

    /// Minimising Orbit's window leaves Orbit the active app. The card must still show.
    func testCardShowsWhileOrbitIsActiveButItsWindowIsMinimised() {
        let minimised = SpeakingCardModel.windowOnScreen(isVisible: true, isMiniaturized: true,
                                                         occlusionVisible: false, appHidden: false)
        XCTAssertFalse(minimised)
        let showsLine = SpeakingCardModel.orbitShowsLine(appActive: true, mainWindowOnScreen: minimised, popoverOpen: false)
        XCTAssertFalse(showsLine, "a minimised window shows nothing")

        let model = SpeakingCardModel()
        let line = SpeakingCardModel.Line(id: "a", category: "nova", text: "Merged.")
        XCTAssertEqual(model.update(playing: line, conditions: .init(enabled: true, appFrontmost: showsLine, muted: false),
                                    now: Date()), .speaking)

        // Closed, and Orbit hidden: the card shows too. Window on screen and active: it does not.
        XCTAssertFalse(SpeakingCardModel.orbitShowsLine(appActive: true, mainWindowOnScreen: false, popoverOpen: false))
        XCTAssertFalse(SpeakingCardModel.windowOnScreen(isVisible: true, isMiniaturized: false, occlusionVisible: true, appHidden: true))
        XCTAssertTrue(SpeakingCardModel.orbitShowsLine(appActive: true,
            mainWindowOnScreen: SpeakingCardModel.windowOnScreen(isVisible: true, isMiniaturized: false, occlusionVisible: true, appHidden: false),
            popoverOpen: false))
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}
