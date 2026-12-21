import AVFoundation
import Sparkle
import SwiftUI
import XCTest
@testable import Pulsar

/// Settings > Voice > Voice volume: the stored level, the player and the row.
@MainActor
final class VoiceVolumeTests: XCTestCase {
    private var home: URL!
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("voice-volume-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: home) }

    private func config() -> PulsarConfig { PulsarConfig(storageRoot: home) }

    /// Two seconds of zero samples, so the real player runs without audible test speech.
    private func player(_ config: PulsarConfig) throws -> ClockedAudioPlayer {
        let url = home.appendingPathComponent("silence.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 88_200))
        buffer.frameLength = 88_200
        buffer.floatChannelData?[0].initialize(repeating: 0, count: Int(buffer.frameLength))
        do { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: buffer) }
        return try ClockedAudioPlayer(url: url, config: config)
    }

    func testDefaultsToFullVolume() { XCTAssertEqual(config().voiceVolume, 1) }

    func testPersistsAcrossLaunches() throws {
        try config().setVoiceVolume(0.35)
        XCTAssertEqual(config().voiceVolume, 0.35)
        try config().setVoiceVolume(0)
        XCTAssertEqual(config().voiceVolume, 0)
    }

    func testBadStoredValuesAreClamped() throws {
        for (stored, expected) in [("-1", 0.0), ("7", 1), ("nan", 1), ("inf", 1), ("loud", 1), ("", 1), ("0.5", 0.5)] {
            try config().set(PulsarConfig.voiceVolumeKey, value: stored)
            XCTAssertEqual(config().voiceVolume, expected, stored)
        }
        try config().setVoiceVolume(-3)
        XCTAssertEqual(config().voiceVolume, 0)
    }

    func testVolumeAndMuteAreSeparate() throws {
        let config = config()
        try config.setVoiceVolume(0)
        XCTAssertFalse(config.isMuted, "0% is not mute")
        try config.set("PULSAR_MUTED", value: "1")
        try config.setVoiceVolume(0.8)
        XCTAssertTrue(config.isMuted, "moving the slider does not unmute")
    }

    func testANewLineStartsAtTheSavedLevel() throws {
        let config = config()
        try config.setVoiceVolume(0.3)
        let player = try player(config)
        defer { player.stop() }
        _ = player.start()
        XCTAssertEqual(player.volume, 0.3, accuracy: 0.001)
    }

    func testMovingTheSliderChangesTheLinePlayingNow() throws {
        let config = config(), player = try player(config)
        LiveAudioPlayers.shared.register(player)
        defer { LiveAudioPlayers.shared.unregister(player); player.stop() }
        guard player.start() else { throw XCTSkip("Audio device unavailable") }
        XCTAssertEqual(player.volume, 1)
        try config.setVoiceVolume(0.4)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.volume, 0.4, accuracy: 0.001)
    }

    func testFadeOutStillReachesZeroWhileTheSliderMoves() async throws {
        let config = config(), player = try player(config)
        try config.setVoiceVolume(0.6)
        LiveAudioPlayers.shared.register(player)
        defer { LiveAudioPlayers.shared.unregister(player); player.stop() }
        guard player.start() else { throw XCTSkip("Audio device unavailable") }
        player.fadeOut()
        try config.setVoiceVolume(0.9)
        try await SafeSleep.sleep(.milliseconds(250))
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.volume, 0, accuracy: 0.001)
    }

    /// Every spoken line, previews and replays included, goes through the one player class.
    func testNoOtherSourceFilePlaysAudio() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let files = (FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
        XCTAssertGreaterThan(files.count, 100)
        for file in files where file.pathExtension == "swift" && file.lastPathComponent != "ClockedAudioPlayer.swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for call in ["AVAudioPlayer(", "AVPlayer(", "AVSpeechSynthesizer(", "NSSound(", "/usr/bin/afplay"] {
                XCTAssertFalse(text.contains(call), "\(file.lastPathComponent) uses \(call)")
            }
        }
    }

    func testSettingsVoiceSectionHoldsTheSlider() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Views/Popover/SettingsView.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private var voiceSection"))
        XCTAssertTrue(source[start.upperBound...].prefix(900).contains("VoiceVolumeRow()"))
    }

    /// Reads and moves the real slider through accessibility, as VoiceOver does. With
    /// PULSAR_UI_SNAPSHOTS (isolated state) it also writes the Settings window in light and dark.
    func testRowRendersAndMovesInLightAndDark() async throws {
        _ = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        for dark in [false, true] {
            let config = config()
            try config.setVoiceVolume(0.6)
            let window = mount(Form { VoiceVolumeRow(config: config) }, size: CGSize(width: 520, height: 160), dark: dark)
            defer { window.contentView = nil; window.close() }
            try await SafeSleep.sleep(.milliseconds(80))
            let slider = try XCTUnwrap(slider(in: try XCTUnwrap(window.contentView)))
            XCTAssertEqual(slider.accessibilityLabel?(), "Voice volume")
            XCTAssertEqual(slider.value(forKey: "accessibilityValueDescription") as? String, "60%")
            XCTAssertEqual(slider.accessibilityPerformDecrement?(), true)
            XCTAssertEqual(config.voiceVolume, 0.55, "one step down")
        }
        guard UISnapshotMode.enabled, let folder = ProcessInfo.processInfo.environment["PULSAR_UI_SNAPSHOTS"] else { return }
        try PulsarConfig.shared.setVoiceVolume(0.6)
        let updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil).updater
        SettingsWindowAction.shared.section = .voice
        for dark in [false, true] {
            let window = mount(SettingsView(viewModel: DashboardViewModel(), updater: updater, store: AgentMapStore()),
                               size: CGSize(width: 760, height: 680), dark: dark)
            defer { window.contentView = nil; window.close() }
            try await SafeSleep.sleep(.milliseconds(400))
            let view = try XCTUnwrap(window.contentView), rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: folder).appendingPathComponent("voice-volume-\(dark ? "dark" : "light").png"))
        }
    }

    private func mount(_ view: some View, size: CGSize, dark: Bool) -> OffscreenTestWindow {
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = NSHostingView(rootView: view)
        window.setContentSize(size)
        window.orderBack(nil)
        return window
    }

    private func slider(in object: AnyObject, depth: Int = 0) -> AnyObject? {
        guard depth < 30 else { return nil }
        if object.accessibilityRole?() == .slider { return object }
        return (object.accessibilityChildren?() ?? []).lazy.compactMap { self.slider(in: $0 as AnyObject, depth: depth + 1) }.first
    }
}
