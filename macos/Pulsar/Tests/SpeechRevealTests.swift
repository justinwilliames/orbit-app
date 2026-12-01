import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

final class SpeechRevealTests: XCTestCase {
    func testWeightedWordStartOffsets() {
        let offsets = SpeechReveal.offsets(words: ["a", "lengthier", "end"], duration: 13)
        XCTAssertEqual(offsets, [0, 1, 10])
        XCTAssertEqual(offsets, offsets.sorted())
        XCTAssertLessThanOrEqual(offsets.last!, 13)
        // The long middle word owns nine seconds; the first owns one.
        XCTAssertGreaterThan(offsets[2] - offsets[1], offsets[1] - offsets[0])
        XCTAssertEqual(SpeechReveal.offsets(words: [], duration: 1), [])
        for duration in [0.0, -1, .infinity, .nan] {
            XCTAssertEqual(SpeechReveal.offsets(words: ["one", "two"], duration: duration), [0, 0])
        }
        XCTAssertEqual(SpeechReveal.offsets(words: ["only"], duration: 2), [0])
    }

    @MainActor
    func testPlaybackRevealAndFullFiveLineHistory() throws {
        let playback = PlaybackState()
        func event(_ id: Int, type: String = "speak", offset: Double = 0) throws -> VoiceActiveEvent {
            let data = try JSONSerialization.data(withJSONObject: [
                "id": String(id), "type": type, "text": "a  lengthier\nend!", "duration": 14, "offset": offset
            ])
            return try JSONDecoder().decode(VoiceActiveEvent.self, from: data)
        }
        try playback.updateFromVoiceActive(event(0))
        XCTAssertEqual(playback.revealedText, "a")
        playback.elapsed = 1
        XCTAssertEqual(playback.revealedText, "a  lengthier")
        playback.elapsed = 10
        XCTAssertEqual(playback.revealedText, playback.currentText)
        try playback.updateFromVoiceActive(event(1, offset: 1))
        XCTAssertEqual(playback.revealedText, "a  lengthier")
        for id in 2...6 { try playback.updateFromVoiceActive(event(id)) }
        XCTAssertEqual(playback.recentLines.count, 5)
        XCTAssertTrue(playback.recentLines.allSatisfy { $0.text == "a  lengthier\nend!" })
        try playback.updateFromVoiceActive(event(6, type: "idle"))
        XCTAssertFalse(playback.isPlaying)
    }

    @MainActor
    func testSpeechAndHistoryTokensMeetAAInBothAppearances() throws {
        func resolve(_ token: Color, _ appearance: NSAppearance) -> NSColor {
            var result = NSColor.black
            appearance.performAsCurrentDrawingAppearance { result = NSColor(token).usingColorSpace(.sRGB)! }
            return result
        }
        func luminance(_ components: [CGFloat]) -> CGFloat {
            let linear = components.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return linear[0] * 0.2126 + linear[1] * 0.7152 + linear[2] * 0.0722
        }
        XCTAssertGreaterThanOrEqual(DesignTokens.TypeSize.body, 13)
        XCTAssertGreaterThanOrEqual(DesignTokens.TypeSize.caption, 12)
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            let background = resolve(DesignTokens.raised, appearance)
            let bg = [background.redComponent, background.greenComponent, background.blueComponent]
            for token in [DesignTokens.textPrimary, DesignTokens.textSecondary] {
                let foreground = resolve(token, appearance)
                let fg = [foreground.redComponent, foreground.greenComponent, foreground.blueComponent]
                let composed = zip(fg, bg).map { $0 * foreground.alphaComponent + $1 * (1 - foreground.alphaComponent) }
                let a = luminance(composed), b = luminance(bg)
                let contrast = (max(a, b) + 0.05) / (min(a, b) + 0.05)
                XCTAssertGreaterThanOrEqual(contrast, 4.5, "\(name): \(contrast)")
            }
        }
    }


    func testSpeakerComesOnlyFromTheLinesOwnAgent() {
        // A plain line right after a Sentinel line is Pulsar, not Sentinel.
        XCTAssertEqual(SpeakingPanel.speakerCategory(isSpeaking: true, agent: nil, last: "sentinel"), "pulsar")
        XCTAssertEqual(SpeakingPanel.speakerCategory(isSpeaking: true, agent: "", last: "sentinel"), "pulsar")
        XCTAssertEqual(SpeakingPanel.speakerCategory(isSpeaking: true, agent: "atlas", last: "pulsar"), "atlas")
        for drone in ["voyager", "sentinel", "nova", "nebula", "echo", "atlas", "iris", "meridian", "vector"] {
            XCTAssertEqual(SpeakingPanel.speakerCategory(isSpeaking: true, agent: drone, last: "pulsar"), drone)
        }
        // After the line ends, the panel keeps the speaker it just showed.
        XCTAssertEqual(SpeakingPanel.speakerCategory(isSpeaking: false, agent: nil, last: "nebula"), "nebula")
    }
}
