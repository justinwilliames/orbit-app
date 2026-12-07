import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import Pulsar

@MainActor
private final class ReplayChatTransport: ChatTransport {
    var writes: [[String: Any]] = []
    var starts: [[String]] = []
    var interrupted = false
    var stopped = false
    var continuation: AsyncStream<ChatTransportEvent>.Continuation?
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        starts.append(arguments)
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        self.continuation = continuation
        return stream
    }
    func write(_ data: Data) throws { writes.append(try JSONSerialization.jsonObject(with: data) as! [String: Any]) }
    func interrupt() throws { interrupted = true }
    func stop() { stopped = true; continuation?.finish() }
}

final class NativeChatTests: XCTestCase {
    private var fixture: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/native-chat-stream.jsonl") }
    private func data() throws -> Data { try Data(contentsOf: fixture) }
    @MainActor private func permissionCenter() throws -> PermissionCenter {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("native-permission-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return PermissionCenter(home: home)
    }

    func testJSONLinesFramesEveryByteIncludingSplitUTF8AndRejectsMalformedAndOversize() throws {
        var decoder = ChatJSONLines(), objects: [[String: Any]] = []
        for byte in try data() { objects += try decoder.append(Data([byte])) }
        XCTAssertEqual(objects.count, 17)
        XCTAssertFalse(decoder.hasRemainder)
        let text = ((objects[4]["event"] as? [String: Any])?["delta"] as? [String: Any])?["text"] as? String
        XCTAssertTrue(try XCTUnwrap(text).contains("café"))
        XCTAssertThrowsError(try decoder.append(Data("bad\n".utf8)))
        var oversized = ChatJSONLines()
        XCTAssertThrowsError(try oversized.append(Data(repeating: 65, count: 4_194_305)))
    }

    @MainActor
    func testMissionsUsesExistingExactUserTransportAndNeverStartsAnotherConversation() async throws {
        let fake = ReplayChatTransport()
        let model = NativeChatModel(transport: fake, permissions: try permissionCenter(), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        model.draft = "Generic initial turn"; model.sendDraft()
        model.receive(try data())
        let id = try XCTUnwrap(model.sessionID)
        let text = "Sam (via Pulsar Missions): Choose ocean"
        XCTAssertFalse(try model.sendMissionAnswer(text, to: .init(cli_session_id: "another-session")))
        XCTAssertEqual(fake.starts.count, 1)
        XCTAssertTrue(try model.sendMissionAnswer(text, to: .init(cli_session_id: id)))
        XCTAssertEqual(fake.starts.count, 1, "Missions must reuse the existing transport")
        let wire = try XCTUnwrap(fake.writes.last), message = try XCTUnwrap(wire["message"] as? [String: Any])
        XCTAssertEqual(wire["type"] as? String, "user")
        XCTAssertEqual(message["role"] as? String, "user")
        XCTAssertEqual(message["content"] as? String, text)
        XCTAssertThrowsError(try model.sendMissionAnswer(text, to: .init(cli_session_id: id)), "Busy sessions must not fork")
        model.disconnect()
        XCTAssertFalse(try model.sendMissionAnswer(text, to: .init(cli_session_id: id)))
    }

    @MainActor
    func testReplayStreamingReconciliationToolArtifactMissionAndPermissionWire() async throws {
        let fake = ReplayChatTransport()
        let model = NativeChatModel(transport: fake, permissionTimeout: 20_000_000, permissions: try permissionCenter(), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        model.draft = "Fixture only"; model.sendDraft()
        model.receive(try data())
        XCTAssertEqual(model.entries.filter { $0.kind == .assistant }.map(\.text), ["**Hello** from the café.\n\n`Replay only` — no network."])
        XCTAssertEqual(model.entries.filter { $0.kind == .tool }.count, 2)
        XCTAssertEqual(model.entries.first { $0.id == "fixture-read" }?.text, "Read · done")
        XCTAssertEqual(model.entries.filter { $0.kind == .artifact }.count, 1)
        XCTAssertEqual(model.entries.filter { $0.kind == .mission }.first?.text, "Review public fixture")
        XCTAssertEqual(model.tools, ["Read", "Artifact", "SendMessage"])
        XCTAssertEqual(model.sessionID, "00000000-0000-4000-8000-000000000001")
        // A result withdraws unanswered controls without manufacturing clicks.
        let responses = fake.writes.compactMap { $0["response"] as? [String: Any] }
        XCTAssertTrue(responses.isEmpty)
        XCTAssertEqual(model.pendingPermissionCount, 0)
        XCTAssertFalse(model.busy)
        model.disconnect()
    }

    @MainActor
    func testAllowOnceDenyTimeoutCancellationAndStagingNeverSends() async throws {
        let fake = ReplayChatTransport()
        let model = NativeChatModel(transport: fake, permissionTimeout: 20_000_000, permissions: try permissionCenter(), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        model.stage("Public mission context"); XCTAssertTrue(fake.writes.isEmpty)
        model.sendDraft()
        let lines = try data().split(separator: 10)
        for line in lines.prefix(13) { model.receive(Data(line) + Data([10])) }
        model.answer("permission-allow", allow: true)
        model.answer("permission-allow", allow: true) // replayed clicks cannot grant twice
        model.answer("permission-deny", allow: false)
        try await SafeSleep.sleep(nanoseconds: 80_000_000)
        let responses = fake.writes.compactMap { $0["response"] as? [String: Any] }
        XCTAssertEqual(responses.count, 3)
        let answer = responses.first { $0["request_id"] as? String == "permission-allow" }?["response"] as? [String: Any]
        XCTAssertEqual(answer?["behavior"] as? String, "allow")
        XCTAssertEqual((answer?["updatedInput"] as? [String: Any])?["file_path"] as? String, "/tmp/public-fixture.txt")
        XCTAssertNil(answer?["updatedPermissions"])
        let denied = responses.filter { ($0["response"] as? [String: Any])?["behavior"] as? String == "deny" }
        XCTAssertEqual(denied.count, 2)
        model.interrupt(); XCTAssertTrue(fake.interrupted)
        model.disconnect(); XCTAssertTrue(fake.stopped)
    }

    @MainActor
    func testQueueResumeAndLateGlyphGenerationCannotContaminateNewTurn() throws {
        let fake = ReplayChatTransport()
        let model = NativeChatModel(transport: fake, permissions: try permissionCenter(), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        model.draft = "One"; model.sendDraft()
        let oldGeneration = model.renderGeneration
        model.draft = "Two"; model.sendDraft()
        XCTAssertEqual(model.queued, ["Two"]); XCTAssertEqual(fake.writes.count, 1)
        model.receive(try data())
        XCTAssertTrue(model.busy); XCTAssertTrue(model.queued.isEmpty)
        model.didDrawGlyph(generation: oldGeneration); XCTAssertNil(model.firstGlyphMilliseconds)
        XCTAssertEqual(fake.starts.count, 1)
        model.disconnect()
        model.draft = "Resume"; model.sendDraft()
        XCTAssertEqual(Array(try XCTUnwrap(fake.starts.last).suffix(2)), ["--resume", "00000000-0000-4000-8000-000000000001"])
        let start = try XCTUnwrap(fake.starts.first)
        // The flags appear only when a helper exists (PermissionBridgeTests covers each case);
        // a config naming a missing helper made Claude exit 1 (7 Dec).
        let hasHelper = PermissionBridge.helper(home: FileManager.default.homeDirectoryForCurrentUser) != nil
        XCTAssertEqual(start.contains("mcp__pulsar_permissions__approve"), hasHelper)
        XCTAssertEqual(start.contains("--mcp-config"), hasHelper)
        XCTAssertFalse(start.contains("stdio"))
        for forbidden in ["--bg", "bypassPermissions", "--dangerously-skip-permissions"] {
            XCTAssertFalse(fake.starts.flatMap { $0 }.contains(forbidden))
        }
        model.newConversation(); XCTAssertNil(model.sessionID); XCTAssertTrue(model.entries.isEmpty)
    }

    @MainActor
    func testNewConversationDiscardsAssistantIndexAndPartialFrameBeforeReplay() throws {
        let model = NativeChatModel(transport: ReplayChatTransport(), permissions: try permissionCenter(), resolve: { nil })
        model.receive(Data(#"{"type":"assistant","message":{"content":"Old answer"}}"#.utf8) + Data([10]))
        model.receive(Data(#"{"type":"assistant","message":{"content":"incomplete"#.utf8))
        XCTAssertEqual(model.entries.filter { $0.kind == .assistant }.map(\.text), ["Old answer"])
        model.newConversation()
        model.receive(Data(#"{"type":"assistant","message":{"content":"New answer"}}"#.utf8) + Data([10]))
        XCTAssertEqual(model.entries.filter { $0.kind == .assistant }.map(\.text), ["New answer"])
        XCTAssertEqual(model.entries.count, 1)
    }

    @MainActor
    func testArtifactURLValidationAndMarkdownTraits() throws {
        let urls = NativeChatModel.artifactURLs("https://claude.ai/artifacts/public-fixture https://claude.ai.evil.test/artifacts/x https://evil.test/artifacts/x http://claude.ai/artifacts/x https://claude.ai/code/x https://claude.ai/public/artifacts/fixture")
        XCTAssertEqual(urls.count, 2)
        let markdown = ChatMarkdown.markdown("**Bold** and `code` and *emphasis*")
        XCTAssertEqual(markdown.string, "Bold and code and emphasis")
        let font = try XCTUnwrap(markdown.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: font).contains(.boldFontMask))
        let blocks = ChatMarkdown.markdown("# Heading\n\n- Item\n\n```swift\nlet fixture = true\n```")
        XCTAssertTrue(blocks.string.contains("Heading\n\n• Item"), blocks.string)
        XCTAssertTrue(blocks.string.contains("let fixture = true"))
        let heading = try XCTUnwrap(blocks.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertGreaterThan(heading.pointSize, 13)
        let store = WKWebsiteDataStore.nonPersistent(), pool = WKProcessPool()
        let configuration = ChatArtifactPane.configuration(store: store, pool: pool)
        XCTAssertTrue(configuration.websiteDataStore === store)
        XCTAssertTrue(configuration.processPool === pool)
        // No WKWebView is loaded; this test never contacts claude.ai.
    }

    @MainActor
    func testKeyboardReturnShiftReturnAndEscape() throws {
        let view = ChatComposerTextView()
        var sends = 0, interrupts = 0
        view.send = { sends += 1 }; view.interrupt = { interrupts += 1 }
        func key(_ code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil, characters: code == 53 ? "\u{1b}" : "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: code))
        }
        view.keyDown(with: try key(36)); XCTAssertEqual(sends, 1)
        view.keyDown(with: try key(36, .shift)); XCTAssertEqual(sends, 1); XCTAssertEqual(view.string, "\n")
        view.keyDown(with: try key(53)); XCTAssertEqual(interrupts, 1)
    }


    @MainActor
    func testSettingsOverrideAndTransportFailuresFailClosed() throws {
        let suite = "NativeChatTests." + UUID().uuidString
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(NativeChatSettings.enabled(in: defaults), NativeChatSettings.defaultEnabled)
        defaults.set(true, forKey: NativeChatSettings.fallbackKey); XCTAssertFalse(NativeChatSettings.enabled(in: defaults))
        defaults.set(false, forKey: NativeChatSettings.fallbackKey); XCTAssertTrue(NativeChatSettings.enabled(in: defaults))
        let fake = ReplayChatTransport()
        let model = NativeChatModel(transport: fake, permissions: try permissionCenter(), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        model.draft = "Fixture"; model.sendDraft()
        for line in try data().split(separator: 10).prefix(13) { model.receive(Data(line) + Data([10])) }
        model.receive(try ChatWire.line(["type": "control_cancel_request", "request_id": "permission-allow"]))
        XCTAssertEqual(model.pendingPermissionCount, 2)
        model.receive(try ChatWire.line(["type": "control_request", "request_id": "unsupported", "request": ["subtype": "future_permission"]]))
        XCTAssertEqual((fake.writes.last?["response"] as? [String: Any])?["subtype"] as? String, "error")
        model.receive(Data("malformed\n".utf8))
        XCTAssertFalse(model.busy); XCTAssertTrue(fake.stopped)
        XCTAssertEqual(model.pendingPermissionCount, 0)
        let missing = NativeChatModel(transport: fake, permissions: try permissionCenter(), resolve: { nil })
        missing.draft = "Retain this draft"; missing.sendDraft()
        XCTAssertEqual(missing.draft, "Retain this draft"); XCTAssertFalse(missing.busy)
    }

    /// Actual OS pipes + a fake executable replay a pre-recorded, public protocol fixture.
    /// No Claude binary, account, network, connector, publisher or speech code is used.
    @MainActor
    func testFakeCLIReplayMeasuresSubmitEventAndDrawnGlyphUnder100msOffscreen() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("native-chat-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try data().write(to: directory.appendingPathComponent("stream.jsonl"))
        let executable = directory.appendingPathComponent("fake-claude")
        let script = #"""
        #!/usr/bin/python3
        import json,sys,time
        from pathlib import Path
        fixture=Path(__file__).with_name('stream.jsonl').read_bytes().splitlines(keepends=True)
        for line in sys.stdin.buffer:
            message=json.loads(line)
            if message.get('type')!='user': continue
            # Stop before result so the test answers permission prompts over real stdin.
            for event in fixture[:-1]:
                sys.stdout.buffer.write(event); sys.stdout.buffer.flush()
                time.sleep(0.005) # Recorded events replayed at 5ms cadence, never a real CLI.
            pending={'permission-allow','permission-deny','permission-timeout'}
            while pending:
                reply=json.loads(sys.stdin.buffer.readline())
                response=reply.get('response',{})
                if reply.get('type')!='control_response': sys.exit(2)
                pending.discard(response.get('request_id'))
                with Path(__file__).with_name('responses.jsonl').open('a') as out: out.write(json.dumps(response)+'\n')
            sys.stdout.buffer.write(fixture[-1]);sys.stdout.buffer.flush()
        """#
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let permissions = try permissionCenter()
        let model = NativeChatModel(transport: ChatProcessTransport(), cwd: directory, permissionTimeout: 500_000_000, permissions: permissions, resolve: { executable })
        let host = NSHostingView(rootView: NativeChatView(model: model, previews: ChatArtifactPreviews(permitsLoading: false)).frame(width: 680, height: 650))
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 650), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; window.orderBack(nil)
        defer { model.disconnect(); window.orderOut(nil); window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        model.draft = "Replay the public fixture"; model.sendDraft()
        let deadline = Date().addingTimeInterval(8)
        while model.firstGlyphMilliseconds == nil && Date() < deadline {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: bitmap)
            }
            try await SafeSleep.sleep(nanoseconds: 1_000_000)
        }
        let submit = try XCTUnwrap(model.firstEventMilliseconds, "\(model.status); entries=\(model.entries.count)")
        let render = try XCTUnwrap(model.firstGlyphMilliseconds, "\(model.status); entries=\(model.entries.count)")
        print(String(format: "NATIVE_CHAT_LATENCY submit_to_first_stream_event_ms=%.3f first_stream_event_to_drawn_glyph_ms=%.3f", submit, render))
        XCTAssertLessThan(render, 100, "Pulsar's own render budget")
        XCTAssertGreaterThan(submit, 0)
        XCTAssertFalse(window.isOnAnyScreen)
        while permissions.pending.count < 3 && Date() < deadline {
            try await SafeSleep.sleep(nanoseconds: 1_000_000)
        }
        model.answer("permission-allow", allow: true); model.answer("permission-deny", allow: false)
        while model.busy && Date() < deadline { try await SafeSleep.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(model.busy)
        let replies = try String(contentsOf: directory.appendingPathComponent("responses.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        XCTAssertEqual(replies.count, 3)
        XCTAssertEqual(replies.filter { ($0["response"] as? [String: Any])?["behavior"] as? String == "allow" }.count, 1)
        XCTAssertEqual(replies.filter { ($0["response"] as? [String: Any])?["behavior"] as? String == "deny" }.count, 2)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/pulsar-native-chat-fixture.png"))
    }
}

final class ChatLaunchOptionsTests: XCTestCase {
    func testOptionsBecomeFlagsAndForkNeedsAResume() {
        var options = ChatLaunchOptions(model: "sonnet", effort: "high", permissionRoute: .stdio, appendSystemPrompt: "  Be brief.  ", allowedTools: ["WebSearch", "WebFetch"])
        options.forkSession = true
        let resumed = ChatWire.arguments(resume: "abc", session: "s", options: options)
        XCTAssertTrue(resumed.contains(["--permission-prompt-tool", "stdio"]))
        XCTAssertFalse(resumed.contains("--mcp-config"))
        XCTAssertTrue(resumed.contains(["--model", "sonnet"]))
        XCTAssertTrue(resumed.contains(["--effort", "high"]))
        XCTAssertTrue(resumed.contains(["--append-system-prompt", "Be brief."]))
        XCTAssertTrue(resumed.contains(["--allowedTools", "WebSearch,WebFetch"]))
        XCTAssertEqual(Array(resumed.suffix(3)), ["--resume", "abc", "--fork-session"])
        let fresh = ChatWire.arguments(resume: nil, session: "s", options: options)
        XCTAssertFalse(fresh.contains("--fork-session"))
        XCTAssertEqual(Array(fresh.suffix(2)), ["--session-id", "s"])
        XCTAssertEqual(ChatLaunchOptions().arguments, [])
    }
}
