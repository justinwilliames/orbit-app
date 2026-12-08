import XCTest
@testable import Pulsar

/// The activity log is written to disk in plain JSON. These tests make sure secret-shaped
/// values never reach that file, whatever a caller passes as a title or outcome.
@MainActor
final class ActivityScrubberTests: XCTestCase {
    /// Fake secrets only. Each one has the shape of a real credential.
    private static let canaries = [
        "sk-ant-api03-CANARYfakeKEY0123456789abcdefghij",
        "xoxb-1234567890-0987654321-CANARYfakeSlackToken",
        "Bearer CANARYfakeBearerValue.abc123",
        "CANARYb64QmFzZTY0IGNhbmFyeSB2YWx1ZSBmb3IgdGVzdHM9PQ0123",
        "deadbeefcafebabe0123456789abcdef00112233445566778899aabbccddeeff",
    ]

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("activity-scrubber-\(UUID().uuidString)")
            .appendingPathComponent("action-activity.json")
    }

    /// Canary: record an entry carrying fake secrets, read the file back from disk and
    /// check that none of the canary strings were written.
    func testCanarySecretsNeverReachTheActivityFile() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let activity = ActionActivity(url: url)
        let secrets = Self.canaries
        activity.record(kind: "Send",
                        title: "Chat with key \(secrets[0]) and \(secrets[4])",
                        outcome: "MCP error: auth \(secrets[2]) failed; slack \(secrets[1]); blob \(secrets[3])")

        let onDisk = try String(contentsOf: url, encoding: .utf8)
        for canary in secrets {
            XCTAssertFalse(onDisk.contains(canary), "canary written to disk: \(canary)")
        }
        XCTAssertFalse(onDisk.contains("CANARY"), "a canary fragment was written to disk")
        for entry in activity.entries {
            XCTAssertFalse(entry.title.contains("CANARY") || entry.outcome.contains("CANARY"))
        }
    }

    /// The restore path goes through `record` too, so it must scrub as well.
    func testRestoreScrubsBeforeWriting() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let activity = ActionActivity(url: url)
        activity.restore(id: "restored", kind: "Accept", title: "Restored \(Self.canaries[1])",
                         outcome: "Sent with \(Self.canaries[0])", time: Date())
        let onDisk = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(onDisk.contains("CANARY"))
    }

    /// Entries written before the scrubber existed are scrubbed when the log loads, and the
    /// next write replaces them on disk.
    func testEntriesSavedBeforeTheScrubberAreScrubbedOnLoad() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = [ActionActivity.Entry(id: "old", time: Date(timeIntervalSince1970: 1), kind: "Send",
                                        title: "Old \(Self.canaries[0])", outcome: "Old \(Self.canaries[2])")]
        try JSONEncoder().encode(old).write(to: url)
        let activity = ActionActivity(url: url)
        XCTAssertEqual(activity.entries.first?.title, "Old [redacted]")
        XCTAssertEqual(activity.entries.first?.outcome, "Old Bearer [redacted]")
        activity.record(kind: "Send", title: "New", outcome: "Sent")
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("CANARY"))
    }

    func testEachPatternIsScrubbed() {
        XCTAssertEqual(ActivityScrubber.scrub("key sk-ant-api03-abcDEF123456_-xyz end"), "key [redacted] end")
        XCTAssertEqual(ActivityScrubber.scrub("key sk-proj-ABCDEFGHIJKLMNOP"), "key [redacted]")
        XCTAssertEqual(ActivityScrubber.scrub("slack xoxb-123456789012-abcdefABCDEF ok"), "slack [redacted] ok")
        XCTAssertEqual(ActivityScrubber.scrub("slack xoxp-1-2-3-abcdefgh"), "slack [redacted]")
        XCTAssertEqual(ActivityScrubber.scrub("slack xoxe.xoxp-1-abcdefghij"), "slack [redacted]")
        XCTAssertEqual(ActivityScrubber.scrub("Authorization: Bearer abc.def-ghi_jkl"), "Authorization: Bearer [redacted]")
        XCTAssertEqual(ActivityScrubber.scrub("bearer abcd1234"), "bearer [redacted]")
        XCTAssertEqual(ActivityScrubber.scrub("hex 0123456789abcdef0123456789ABCDEF done"), "hex [redacted] done")
        XCTAssertEqual(ActivityScrubber.scrub("b64 QmFzZTY0IGNhbmFyeSB2YWx1ZSBmb3IgdGVzdHM9PQ0123+/Zz== done"), "b64 [redacted] done")
    }

    func testOrdinaryTextIsUnchanged() {
        let kept = [
            "Removed locally · queued for Orchestrator",
            "Draft retained — open the Orchestrator to send it",
            "Session 9e8d7c6b-5a49-4382-9172-a0b1c2d3e4f5",
            "local_207c303f-0153-4ffe-8dd9-e47d8cdd4884",
            "/Users/someone/code/pulsar-layout-2/macos/Pulsar/Sources/CommandCentre/ActionActivity.swift",
            "testCanarySecretsNeverReachTheActivityFileWhenRecorded",
            "commit 1b83c47 on main",
            "Ask the desk about skin checks",
            "",
        ]
        for text in kept { XCTAssertEqual(ActivityScrubber.scrub(text), text) }
    }

    func testRegisteredSecretsAreScrubbedWhateverTheirShape() {
        let secret = "plain words key 42"
        XCTAssertEqual(ActivityScrubber.scrub("error: \(secret) rejected"), "error: \(secret) rejected")
        ActivityScrubber.register(secret: secret)
        defer { ActivityScrubber.unregister(secret: secret) }
        XCTAssertEqual(ActivityScrubber.scrub("error: \(secret) rejected"), "error: [redacted] rejected")
        // Values too short to register are ignored, so common words are never scrubbed.
        ActivityScrubber.register(secret: "the")
        XCTAssertEqual(ActivityScrubber.scrub("the plan"), "the plan")
    }
}
