import AppKit
import CryptoKit
import Misaki
import XCTest
@testable import Pulsar

final class VoiceFixTests: XCTestCase {
    private func normalizer(british: Bool = false) throws -> SpeechNormalizer {
        let entries = try JSONDecoder().decode([SpeechNormalizer.Entry].self, from: Data(contentsOf: PronunciationLexicon.bundledURL))
        return SpeechNormalizer(entries: entries, g2p: try G2P(british: british, unk: ""))
    }
    private func assertNoDrops(_ text: String, g2p: G2P, file: StaticString = #filePath, line: UInt = #line) {
        let result = g2p(text)
        XCTAssertFalse(result.phonemes.isEmpty, file: file, line: line)
        for token in result.tokens where token.text.contains(where: \.isLetter) {
            XCTAssertFalse((token.phonemes ?? "").isEmpty, "Dropped \(token.text) in \(text)", file: file, line: line)
        }
    }
    func testBeforeAfterPhonemes() throws {
        let lines = ["CI's green on the DMG for AU and NZ.", "Pulsar and Orbit shipped v1.2 at 3:45pm.", "Sentinel found 2 issues in PR 412.", "HubSpot and Braze synced 1,250 contacts.", "Meridian checked the UTM tags on commit 7926b83."]
        for british in [false, true] {
            let n = try normalizer(british: british)
            print("ACCENT \(british ? "en-gb" : "en-us")")
            for line in lines {
                let normalized = n.normalize(line)
                print("LINE: \(line)\nBEFORE: \(n.g2p(line).phonemes)\nTEXT: \(normalized)\nAFTER: \(n.g2p(normalized).phonemes)")
                assertNoDrops(normalized, g2p: n.g2p)
            }
        }
    }
    func testCapsWordsSpokenAcronymsSpelled() throws {
        for british in [false, true] {
            let n = try normalizer(british: british)
            for word in ["DONE", "LIVE", "NOT", "WAIT", "READY"] {
                let out = n.normalize(word)
                XCTAssertEqual(out, word.lowercased(), "\(word) should be spoken as a word")
            }
            for word in ["API", "SMS", "URL", "CLI", "UX", "AI", "QZX"] {
                let out = n.normalize(word)
                XCTAssertEqual(out.components(separatedBy: "](/").count - 1, word.count, "\(word) should be spelled: \(out)")
                assertNoDrops(out, g2p: n.g2p)
            }
        }
    }
    func testRealWordsNeverSpelled() throws {
        let n = try normalizer()
        for word in ["canvases", "booked", "rescheduled", "Sinch", "Twilio", "Inngest", "Fernhill", "flurbleQuux", "pulsarQueueDepth", "Zorbified", "replatforming"] {
            let out = n.normalize(word)
            print("WORD \(word) -> \(out) -> \(n.g2p(out).phonemes)")
            XCTAssertFalse(out.contains("[\(word.lowercased().first!)](/"), "\(word) was spelled: \(out)")
            assertNoDrops(out, g2p: n.g2p)
        }
        // camelCase splits into its known parts.
        XCTAssertEqual(n.pronounce("flurbleQueue")?.hasSuffix(" queue"), true)
        // Inflections strip to the stem and add the suffix's own sound.
        XCTAssertEqual(n.pronounce("sinches"), "[sinches](/sˈɪnʧᵻz/)")
        XCTAssertEqual(n.pronounce("sinched"), "[sinched](/sˈɪnʧt/)")
        XCTAssertNil(n.letterToSound("xkcd"))
    }
    func testSampleSentence() throws {
        let line = "DONE. The API canvases rescheduled via Braze and Sinch; HubSpot is LIVE, NOT paused."
        for british in [false, true] {
            let n = try normalizer(british: british)
            let out = n.normalize(line)
            print("SAMPLE \(british ? "en-gb" : "en-us")\nIN:  \(line)\nOUT: \(out)\nPHONEMES: \(n.g2p(out).phonemes)")
            XCTAssertTrue(out.hasPrefix("done."))
            XCTAssertTrue(out.contains("is live, not paused."))
            XCTAssertTrue(out.contains("canvases rescheduled"))
            XCTAssertTrue(out.contains("[Sinch](/sˈɪnʧ/)"))
            XCTAssertEqual(out.components(separatedBy: "](/").count - 1, 4) // A P I + Sinch
            assertNoDrops(out, g2p: n.g2p)
        }
    }
    func testBundledDefaultsMergeIntoExistingLexicon() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("pronunciations.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // An older install: its own copy, one user edit of a bundled word, no Sinch.
        let user = [SpeechNormalizer.Entry(word: "braze", replacement: "brays"),
                    SpeechNormalizer.Entry(word: "ExampleWord", replacement: "example", caseSensitive: true)]
        let original = try JSONEncoder().encode(user)
        try original.write(to: url)
        let loaded = try PronunciationLexicon.load(at: url)
        XCTAssertEqual(Array(loaded.prefix(2)), user)
        XCTAssertEqual(loaded.filter { $0.word.lowercased() == "braze" }, [user[0]])
        XCTAssertTrue(loaded.contains { $0.word == "Sinch" })
        XCTAssertEqual(try Data(contentsOf: url), original, "the user's file is never rewritten")
        let n = SpeechNormalizer(entries: loaded, g2p: try G2P(british: false, unk: ""))
        XCTAssertEqual(n.normalize("Braze"), "brays")
        XCTAssertEqual(n.normalize("Sinch"), "[Sinch](/sˈɪnʧ/)")
    }
    func testLexiconFeaturesFallbackAndCase() throws {
        let n = try normalizer()
        XCTAssertEqual(n.g2p("[example](/ɛɡzæmpəl/)").phonemes, "ɛɡzæmpəl")
        let normalized = n.normalize("XYZ QZX's flurbleQuux PUL-sar & / → 42% 21st v2.3 9:05am 7abc123")
        assertNoDrops(normalized, g2p: n.g2p)
        for word in ["percent", "version", "a commit"] { XCTAssertTrue(normalized.contains(word)) }
        XCTAssertFalse(normalized.contains("7abc123"))
        XCTAssertTrue(n.wouldDrop("flurblequux"))
        let custom = SpeechNormalizer(entries: [.init(word: "ExampleWord", replacement: "hello", caseSensitive: true)], g2p: n.g2p)
        XCTAssertEqual(custom.normalize("ExampleWord"), "hello")
        XCTAssertNotEqual(custom.normalize("exampleword"), "hello")
        assertNoDrops(custom.normalize("exampleword"), g2p: n.g2p)
        for entry in n.entries { assertNoDrops(n.normalize(entry.word), g2p: n.g2p) }
    }
    func testLexiconCreatedOnceAndUserEditsPreserved() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("pronunciations.json")
        XCTAssertFalse(try PronunciationLexicon.load(at: url).isEmpty)
        let custom = [SpeechNormalizer.Entry(word: "ExampleWord", replacement: "example", caseSensitive: true)]
        try JSONEncoder().encode(custom).write(to: url)
        XCTAssertEqual(try PronunciationLexicon.load(at: url), PronunciationLexicon.merged(user: custom, bundled: PronunciationLexicon.bundled))
        XCTAssertEqual(try PronunciationLexicon.load(at: url).first, custom[0])
        try Data("invalid".utf8).write(to: url)
        XCTAssertThrowsError(try PronunciationLexicon.load(at: url))
    }
    func testAccentAndSharedTextProcessors() throws {
        XCTAssertEqual(SpeechNormalizer.language(for: "bm_daniel"), "en-gb")
        XCTAssertEqual(SpeechNormalizer.language(for: "af_heart"), "en-us")
        let british = try SpeechG2P.processor(for: "bf_alice")
        let american = try SpeechG2P.processor(for: "am_michael")
        XCTAssertTrue(british === (try SpeechG2P.processor(for: "bm_george")))
        XCTAssertTrue(american === (try SpeechG2P.processor(for: "af_sarah")))
        XCTAssertNotEqual(british("tomato").phonemes, american("tomato").phonemes)
    }
    @MainActor
    func testEverySurfaceResolvesTheSameCast() {
        XCTAssertEqual(DroneRegistry.drones.count, 10) // supplied cast: Pulsar + nine drones
        let voices = DroneRegistry.drones.map(\.kokoroVoice)
        XCTAssertEqual(Set(voices).count, voices.count)
        for speaker in DroneRegistry.drones {
            let c = speaker.category
            XCTAssertEqual(PlaybackState.resolvedCategory(c), c)
            XCTAssertEqual(AgentBar.resolvedCategory(c), c)
            XCTAssertEqual(SeatMarkIdentity(category: c).portraitCategory, c)
            XCTAssertEqual(DroneFace.portraitResourceName(for: c), speaker.portraitAsset)
            XCTAssertEqual(PortraitView.frameSet(for: c), c)
            XCTAssertEqual(droneRole(for: c), speaker.role)
            XCTAssertEqual(DroneRegistry.voice(for: c), speaker.nativeVoice)
            XCTAssertEqual(NativeVoiceClient.voice(forAgent: c), speaker.nativeVoice)
            XCTAssertFalse(speaker.nativeVoice.isEmpty)
            XCTAssertFalse(speaker.colour.isEmpty)
            XCTAssertEqual(KokoroVoiceClient.voice(forAgent: c), speaker.kokoroVoice)
            XCTAssertTrue(KokoroVoiceClient.englishVoices.contains(speaker.kokoroVoice))
            if c != "pulsar" { XCTAssertNotEqual(KokoroVoiceClient.voice(forAgent: c), KokoroVoiceClient.pulsarVoice) }
            for area in speaker.areas { XCTAssertEqual(DroneRegistry.category(forArea: area), c) }
        }
        XCTAssertEqual(DroneRegistry.speaker(for: "unknown").category, "atlas")
        XCTAssertEqual(DroneRegistry.speaker(for: "orchestrator").category, "pulsar")
        XCTAssertEqual(Set(KokoroVoiceClient.requiredVoices), Set(voices))
        XCTAssertEqual(KokoroVoiceClient.englishVoices.count, 28)
        XCTAssertEqual(DroneRegistry.speaker(for: "atlas").kokoroVoice, "am_michael")
    }
    func testAssetDimensionsAndPersonality() throws {
        XCTAssertTrue(DroneRegistry.promptPreamble.contains("You are not an agent or an AI"))
        var examples = Set<String>()
        for speaker in DroneRegistry.drones {
            let assets = [speaker.portraitAsset, speaker.blinkAsset] + (0..<5).map { speaker.mouthFramePrefix + String($0) }
            var dimensions = Set<String>()
            for asset in assets {
                let url = try XCTUnwrap(PulsarResources.url(forResource: asset, withExtension: "png"))
                let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
                dimensions.insert("\(image.pixelsWide)×\(image.pixelsHigh)")
                if image.pixelsWide < 280 || image.pixelsHigh < 280 { print("ASSET BELOW 2x: \(asset) \(image.pixelsWide)×\(image.pixelsHigh)") }
            }
            print("ASSETS \(speaker.category): \(dimensions.sorted().joined(separator: ", ")) (portrait, five mouth frames, blink)")
            if speaker.category == "pulsar" { continue }
            let p = try XCTUnwrap(speaker.personality)
            for value in [p.bio, p.humour, p.talk] { XCTAssertFalse(value.isEmpty) }
            XCTAssertFalse(p.examples.isEmpty)
            let prompt = DroneRegistry.personalityPrompt(for: speaker.category)
            for value in [DroneRegistry.promptPreamble, p.bio, p.talk, p.humour] + p.examples { XCTAssertTrue(prompt.contains(value)) }
            for example in p.examples { XCTAssertTrue(examples.insert(example).inserted) }
        }
    }
    @MainActor
    func testCastColourContrast() throws {
        func luminance(_ c: NSColor) -> Double {
            let rgb = c.usingColorSpace(.sRGB)!
            let components: [Double] = [Double(rgb.redComponent), Double(rgb.greenComponent), Double(rgb.blueComponent)]
            let v: [Double] = components.map { value -> Double in
                value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return v[0] * 0.2126 + v[1] * 0.7152 + v[2] * 0.0722
        }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            var colors = Set<String>()
            appearance.performAsCurrentDrawingAppearance {
                let bg = luminance(NSColor(DesignTokens.raised))
                for speaker in DroneRegistry.drones {
                    let color = NSColor(speaker.color).usingColorSpace(.sRGB)!
                    let fg = luminance(color)
                    let ratio = (max(bg, fg) + 0.05) / (min(bg, fg) + 0.05)
                    print(String(format: "CONTRAST %@ %@: %.2f:1", speaker.category, name.rawValue, ratio))
                    XCTAssertGreaterThanOrEqual(ratio, 3)
                    XCTAssertTrue(colors.insert(color.description).inserted)
                }
            }
        }
    }
    func testOverridesAndSelectiveDownloads() throws {
        XCTAssertEqual(KokoroVoiceClient.resolvedVoice(forAgent: "atlas", override: "bm_lewis"), "bm_lewis")
        XCTAssertEqual(KokoroVoiceClient.resolvedVoice(forAgent: "atlas", override: "invalid"), "am_michael")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("voices"), withIntermediateDirectories: true)
        let model = root.appendingPathComponent("kokoro-v1_0.safetensors")
        XCTAssertTrue(FileManager.default.createFile(atPath: model.path, contents: Data()))
        let handle = try FileHandle(forWritingTo: model)
        try handle.truncate(atOffset: UInt64(KokoroVoiceClient.expectedWeightsBytes))
        try handle.close()
        let missing = KokoroModelManager.filesForDownload(requested: nil, directory: root)
        XCTAssertFalse(missing.contains("kokoro-v1_0.safetensors"))
        XCTAssertTrue(missing.contains("voices/am_michael.npy"))
        XCTAssertEqual(KokoroModelManager.filesForDownload(requested: ["voices/bm_lewis.npy"], directory: root), ["voices/bm_lewis.npy"])
        let entry = try JSONDecoder().decode(SpeechNormalizer.Entry.self, from: Data(#"{"word":"ExampleWord","replacement":"hello"}"#.utf8))
        XCTAssertFalse(entry.caseSensitive)
    }

    func testUpdateComparisonIncludingSameSizeChange() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("original".utf8).write(to: url)
        let hash = SHA256.hash(data: Data("original".utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertFalse(try KokoroModelManager.fileChanged(url, remoteSize: 8, sha256: hash))
        XCTAssertTrue(try KokoroModelManager.fileChanged(url, remoteSize: 9, sha256: ""))
        try Data("modified".utf8).write(to: url)
        XCTAssertTrue(try KokoroModelManager.fileChanged(url, remoteSize: 8, sha256: hash))
        XCTAssertFalse(try KokoroModelManager.fileChanged(url, remoteSize: 8, sha256: ""))
        XCTAssertThrowsError(try KokoroModelManager.fileChanged(url, remoteSize: nil, sha256: ""))
    }

    func testPreambleNeverShipsWithoutGuardrails() throws {
        XCTAssertTrue(DroneRegistry.promptGuardrails.contains("Every existing rule still applies"))
        XCTAssertTrue(DroneRegistry.promptGuardrails.contains("Never claim to be human"))
        XCTAssertTrue(DroneRegistry.promptGuardrails.contains("Never invent facts"))
        for drone in ["voyager", "sentinel", "nova", "nebula", "echo", "atlas", "iris", "meridian", "vector"] {
            let prompt = DroneRegistry.personalityPrompt(for: drone)
            XCTAssertTrue(prompt.hasPrefix(DroneRegistry.promptPreamble + "\n" + DroneRegistry.promptGuardrails), drone)
        }
        // The shell-side prompt builder (installed with the skill) must do the same.
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/claude-integration/scripts/cast-data.py")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script.path, "--all"]
        process.environment = ["PATH": "/usr/bin:/bin", "PULSAR_SETTINGS_JSON": "{}"]
        let pipe = Pipe(); process.standardOutput = pipe
        try process.run(); process.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let preambles = out.components(separatedBy: DroneRegistry.promptPreamble).count - 1
        let paired = out.components(separatedBy: DroneRegistry.promptPreamble + "\n" + DroneRegistry.promptGuardrails).count - 1
        XCTAssertEqual(preambles, 9)
        XCTAssertEqual(paired, preambles)
    }

    func testNoWhatsNewBannerAnywhere() throws {
        // The owner asked for the What's new banner to go (1 Dec 2026). Nothing renders it.
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        for file in files {
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("WhatsNewBar"), file.lastPathComponent)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: sources.appendingPathComponent("Resources/whats-new.json").path))
    }
}
