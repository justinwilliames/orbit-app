import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import Foundation
import Darwin
import XCTest
@testable import Pulsar

@MainActor
private final class RemoteFixtureTransport: ChatTransport {
    var writes: [Data] = []
    var arguments: [String] = []
    var continuation: AsyncStream<ChatTransportEvent>.Continuation?
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        self.arguments = arguments
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        self.continuation = continuation
        return stream
    }
    func write(_ data: Data) throws { writes.append(data) }
    func interrupt() throws { writes.append(Data([3])) }
    func stop() { continuation?.finish() }
}

private final class FailingFixtureTransport: ChatTransport {
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> { AsyncStream { $0.finish() } }
    func write(_ data: Data) throws { throw CocoaError(.fileWriteUnknown) }
    func interrupt() throws {}
    func stop() {}
}

final class NativeChatRemoteTests: XCTestCase {
    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pulsar-remote-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    @MainActor
    private func waitUntil(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let end = Date().addingTimeInterval(8)
        while !predicate(), Date() < end { try await SafeSleep.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(predicate(), "Fixture did not reach expected state", file: file, line: line)
    }

    func testEnvironmentIsMinimalAndRemovesAllClaudeMarkers() {
        let clean = ChatEnvironment.clean(home: URL(fileURLWithPath: "/fixture/home"), source: [
            "CLAUDECODE": "1", "CLAUDE_CODE_CHILD_SESSION": "1", "CLAUDE_FUTURE_MARKER": "1",
            "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "UNRELATED_SECRET": "fixture"
        ])
        XCTAssertEqual(Set(clean.keys), Set(["HOME", "PATH", "LANG", "USER", "TMPDIR", "SHELL"]))
        XCTAssertEqual(clean["HOME"], "/fixture/home")
        XCTAssertFalse(clean.keys.contains { $0.hasPrefix("CLAUDE") })
    }

    func testTrustIsAtomicPreservesConfigAndOnlyAcceptsOwnedFolder() throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let workspace = ChatWorkspace(home: root)
        let original: [String: Any] = ["otherSetting": "keep", "projects": ["/fixture/unrelated": ["hasTrustDialogAccepted": false]]]
        let oldBytes = try JSONSerialization.data(withJSONObject: original)
        try oldBytes.write(to: workspace.config)
        let held = try FileHandle(forReadingFrom: workspace.config)
        defer { try? held.close() }
        let oldInode = try FileManager.default.attributesOfItem(atPath: workspace.config.path)[.systemFileNumber] as? NSNumber
        let folder = try workspace.prepare()
        // An open reader sees the entire old file after replacement, not a partial write.
        XCTAssertEqual(try held.readToEnd(), oldBytes)
        let newInode = try FileManager.default.attributesOfItem(atPath: workspace.config.path)[.systemFileNumber] as? NSNumber
        XCTAssertNotEqual(oldInode, newInode)
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: workspace.config)) as? [String: Any])
        XCTAssertEqual(config["otherSetting"] as? String, "keep")
        let projects = try XCTUnwrap(config["projects"] as? [String: [String: Any]])
        XCTAssertEqual(Set(projects.keys), Set(["/fixture/unrelated", folder.path]))
        XCTAssertEqual(projects["/fixture/unrelated"]?["hasTrustDialogAccepted"] as? Bool, false)
        XCTAssertEqual(projects[folder.path]?["hasTrustDialogAccepted"] as? Bool, true)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: workspace.config.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let before = try Data(contentsOf: workspace.config)
        XCTAssertThrowsError(try workspace.acceptTrust(for: root))
        XCTAssertEqual(try Data(contentsOf: workspace.config), before)
        _ = try workspace.prepare()
        XCTAssertEqual(try Data(contentsOf: workspace.config), before)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasPrefix(".claude.json.pulsar-") })
    }

    func testTrustRejectsMalformedConfigAndSymlinkFolderWithoutChangingEither() throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let workspace = ChatWorkspace(home: root)
        try Data("invalid fixture".utf8).write(to: workspace.config)
        XCTAssertThrowsError(try workspace.prepare())
        XCTAssertEqual(try String(contentsOf: workspace.config, encoding: .utf8), "invalid fixture")
        try FileManager.default.removeItem(at: workspace.directory)
        try FileManager.default.createSymbolicLink(at: workspace.directory, withDestinationURL: root)
        XCTAssertThrowsError(try workspace.prepare())
    }

    func testTranscriptTailReadsOnlyNewBytesAndPreservesSplitRecords() throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("session.jsonl")
        var tail = ChatTranscriptTail(url: file), decoder = ChatJSONLines()
        XCTAssertTrue(try tail.read().isEmpty)
        try Data("{\"uuid\":\"café\"".utf8).write(to: file)
        XCTAssertTrue(try decoder.append(tail.read()).isEmpty)
        let writer = try FileHandle(forWritingTo: file); defer { try? writer.close() }
        try writer.seekToEnd(); try writer.write(contentsOf: Data("}\n".utf8))
        XCTAssertEqual(try decoder.append(tail.read()).first?["uuid"] as? String, "café")
        XCTAssertTrue(try tail.read().isEmpty)
        try writer.truncate(atOffset: 0)
        XCTAssertThrowsError(try tail.read())
    }

    /// Real PTY, isolated HOME, no Claude binary/network/account/GUI. The fake
    /// waits for the two setup Enters, then records exactly one bracketed paste.
    @MainActor
    func testFakePTYSetupCleanEnvironmentBidirectionalTranscriptAndUUIDDedupe() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("fake-claude")
        let script = #"""
        #!/usr/bin/python3
        import os,sys,json,re,tty
        from pathlib import Path
        assert os.isatty(0) and os.isatty(1)
        tty.setraw(0)
        home=Path(os.environ['HOME'])
        (home/'env.json').write_text(json.dumps(dict(os.environ)))
        (home/'args.json').write_text(json.dumps(sys.argv[1:]))
        (home/'pid.txt').write_text(str(os.getpid()))
        assert '--remote-control' in sys.argv and '--permission-mode' in sys.argv
        assert sys.argv[sys.argv.index('--remote-control')+1]=='Pulsar'
        sid=sys.argv[sys.argv.index('--session-id')+1]
        def output(text): os.write(1,text.encode())
        output('\x1b[36mChoose the text style that looks best with your terminal\x1b[0m')
        assert os.read(0,1)==b'\r'
        output('Security notes: Press Enter to continue')
        assert os.read(0,1)==b'\r'
        output('/remote-control is active\r\nhttps://claude.ai/code/session_public-fixture\r\n')
        data=b''
        while not data.endswith(b'\x1b[201~\r'): data+=os.read(0,1)
        (home/'input.bin').write_bytes(data)
        text=data[len(b'\x1b[200~'):-len(b'\x1b[201~\r')].decode()
        project=re.sub('[^a-zA-Z0-9]','-',os.getcwd())
        transcript=home/'.claude'/'projects'/project/(sid+'.jsonl')
        transcript.parent.mkdir(parents=True,exist_ok=True)
        def record(uuid,role,content,stop=None):
            return json.dumps({'uuid':uuid,'sessionId':sid,'type':role,'message':{'role':role,'content':content,'stop_reason':stop}})+'\n'
        with transcript.open('a') as out:
            out.write(record('typed-fixture','user',text));out.flush()
            out.write(record('answer-fixture','assistant',[{'type':'text','text':'From the fake CLI café'}],'end_turn'));out.flush()
        # Phone-originated data is appended without any Pulsar stdin submission.
        phone=record('phone-fixture','user','Sent from the phone fixture')
        with transcript.open('a') as out:
            out.write(phone);out.write(phone);out.flush()
            out.write(record('phone-answer','assistant',[{'type':'text','text':'Phone answer'}],'end_turn'));out.flush()
        output('Do you want to proceed?\r\n  1. Yes\r\n  2. Yes, always allow\r\n  3. No\r\n')
        reply=os.read(0,2)
        (home/'permission.bin').write_bytes(reply)
        while True:
            extra=os.read(0,4096)
            with (home/'extra.bin').open('ab') as out: out.write(extra)
        """#
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let workspace = ChatWorkspace(home: root)
        let contaminated = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "CLAUDE_CODE_CHILD_SESSION": "fixture", "CLAUDE_OTHER_MARKER": "fixture", "CLAUDECODE": "1"]
        let pty = ChatPTYTransport(environment: ChatEnvironment.clean(home: root, source: contaminated))
        let remote = ChatRemoteTransport(workspace: workspace, terminal: pty)
        let permissions = PermissionCenter(home: root)
        let model = NativeChatModel(transport: remote, permissionTimeout: 300_000_000, permissions: permissions, resolve: { executable })
        defer { model.disconnect() }
        model.draft = "Pulsar typed\nsecond line"; model.sendDraft()
        try await waitUntil { model.entries.contains { $0.id == "phone-answer" } }
        if !model.entries.contains(where: { $0.id == "phone-answer" }) {
            let expected = workspace.transcript(session: model.sessionID ?? "missing")
            let files = (FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".jsonl") }
            XCTFail("status=\(model.status) expected=\(expected.path) transcriptFiles=\(files)")
        }
        XCTAssertEqual(model.phoneURL?.absoluteString, "https://claude.ai/code/session_public-fixture")
        XCTAssertEqual(model.entries.filter { $0.id == "phone-fixture" }.count, 1)
        XCTAssertEqual(model.entries.filter { $0.kind == .user }.count, 2)
        XCTAssertEqual(model.entries.first { $0.id == "typed-fixture" }?.text, "Pulsar typed\nsecond line")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("input.bin")), Data("\u{1b}[200~Pulsar typed\nsecond line\u{1b}[201~\r".utf8))
        let env = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("env.json"))) as? [String: String])
        XCTAssertFalse(env.keys.contains { $0.hasPrefix("CLAUDE") })
        XCTAssertEqual(env["HOME"], root.path)
        try await waitUntil { FileManager.default.fileExists(atPath: root.appendingPathComponent("permission.bin").path) }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("permission.bin")), Data("3\r".utf8))
        XCTAssertTrue(permissions.prompts.contains { $0.state == "timeout" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("extra.bin").path))
        XCTAssertFalse(NativeChatSettings.defaultEnabled, "the CLI chat is opt-in; claude.ai is the default")
        let pid = try XCTUnwrap(Int32(String(contentsOf: root.appendingPathComponent("pid.txt"), encoding: .utf8)))
        model.disconnect()
        try await waitUntil { Darwin.kill(pid, 0) == -1 && errno == ESRCH }
    }

    @MainActor
    func testVoiceUsesRemoteControlInputAndSpeaksOnlyItsOwnCompletedTurn() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let terminal = RemoteFixtureTransport(), fallback = RemoteFixtureTransport()
        let remote = ChatRemoteTransport(workspace: ChatWorkspace(home: root), terminal: terminal, fallback: fallback)
        let permissions = PermissionCenter(home: root)
        let model = NativeChatModel(transport: remote, permissions: permissions, resolve: { URL(fileURLWithPath: "/fixture/claude") })
        defer { model.disconnect() }
        var spoken: [String] = []
        model.draft = "Typed first"; model.sendDraft()
        model.draft = "Keep this unsent draft"
        model.sendVoiceText("Recognised voice\nsecond line", reply: { spoken.append($0) })
        terminal.continuation?.yield(.bytes(Data("/remote-control is active https://claude.ai/code/session_voice\n".utf8)))
        try await waitUntil { terminal.writes.count == 1 }
        XCTAssertTrue(terminal.arguments.contains("--remote-control"))
        func turn(_ id: String, text: String, answer: String) throws -> Data {
            try ChatWire.line(["type": "user", "uuid": "user-" + id, "message": ["content": text]]) +
            ChatWire.line(["type": "assistant", "uuid": "answer-" + id, "message": ["content": [["type": "text", "text": answer]], "stop_reason": "end_turn"]]) +
            ChatWire.line(["type": "system", "subtype": "turn_duration", "uuid": "duration-" + id])
        }
        let typed = try turn("typed", text: "Typed first", answer: "Typed reply.")
        model.receiveTranscript(typed)
        XCTAssertTrue(spoken.isEmpty)
        XCTAssertEqual(terminal.writes, [Data("\u{1b}[200~Typed first\u{1b}[201~\r".utf8),
                                         Data("\u{1b}[200~Recognised voice\nsecond line\u{1b}[201~\r".utf8)])
        terminal.continuation?.yield(.bytes(Data("Do you want to proceed?\n  1. Yes\n  2. No\n".utf8)))
        try await waitUntil { !permissions.pending.isEmpty }
        // Resume replay cannot consume the queued voice callback or its permission card.
        model.receiveTranscript(typed)
        XCTAssertTrue(model.busy); XCTAssertFalse(permissions.pending.isEmpty)
        XCTAssertTrue(spoken.isEmpty)
        permissions.userClicked(try XCTUnwrap(permissions.pending.first?.id), choice: .once)
        let voice = try turn("voice", text: "Recognised voice\nsecond line", answer: "The voice work is complete. Details remain in chat.")
        model.receiveTranscript(voice); model.receiveTranscript(voice)
        XCTAssertEqual(spoken, ["The voice work is complete. Details remain in chat."])
        XCTAssertEqual(model.entries.filter { $0.kind == .user }.count, 2)
        XCTAssertEqual(model.draft, "Keep this unsent draft")
        XCTAssertFalse(model.busy)
        XCTAssertTrue(fallback.arguments.isEmpty); XCTAssertTrue(fallback.writes.isEmpty)
    }

    @MainActor
    func testUnsupportedRemoteControlFallsBackBeforeSendingAndRetainsPhase0Wire() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let terminal = RemoteFixtureTransport(), fallback = RemoteFixtureTransport()
        let remote = ChatRemoteTransport(workspace: ChatWorkspace(home: root), terminal: terminal, fallback: fallback)
        let model = NativeChatModel(transport: remote, resolve: { URL(fileURLWithPath: "/fixture/claude") })
        defer { model.disconnect() }
        model.draft = "Fallback fixture"; model.sendDraft()
        XCTAssertTrue(terminal.writes.isEmpty)
        terminal.continuation?.yield(.bytes(Data("error: unknown option '--remote-control'\n".utf8)))
        try await waitUntil { fallback.writes.count == 1 }
        let sessionIndex = try XCTUnwrap(terminal.arguments.firstIndex(of: "--session-id"))
        XCTAssertEqual(fallback.arguments, ChatWire.arguments(resume: nil, session: terminal.arguments[sessionIndex + 1], cwd: URL(fileURLWithPath: try ChatWorkspace.realPath(ChatWorkspace(home: root).directory)), home: root))
        XCTAssertEqual(fallback.writes, [try ChatWire.user("Fallback fixture")])
        try await waitUntil { model.remoteControlStatus == "Phone access unavailable" }
        XCTAssertNil(model.phoneURL)
        XCTAssertEqual(model.entries.filter { $0.kind == .user }.map(\.text), ["Fallback fixture"])
        fallback.continuation?.yield(.bytes(try ChatWire.line(["type": "result", "session_id": "fixture-resume"])))
        try await waitUntil { !model.busy }
    }

    @MainActor
    func testStartupTimeoutFallsBackAndLateRemoteOutputCannotSendTwice() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let terminal = RemoteFixtureTransport(), fallback = RemoteFixtureTransport()
        let remote = ChatRemoteTransport(workspace: ChatWorkspace(home: root), terminal: terminal, fallback: fallback, startupTimeout: 10_000_000)
        let model = NativeChatModel(transport: remote, resolve: { URL(fileURLWithPath: "/fixture/claude") })
        defer { model.disconnect() }
        model.draft = "Timeout fixture"; model.sendDraft()
        try await waitUntil { fallback.writes.count == 1 }
        terminal.continuation?.yield(.bytes(Data("/remote-control is active https://claude.ai/code/session_late".utf8)))
        XCTAssertTrue(terminal.writes.isEmpty)
        XCTAssertNil(model.phoneURL)
        XCTAssertEqual(fallback.writes.count, 1)
    }
    @MainActor
    func testFakePTYUnavailableUsesActualStreamJSONFallbackOnce() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("fake-unavailable")
        let script = #"""
        #!/usr/bin/python3
        import os,sys,json
        from pathlib import Path
        home=Path(os.environ['HOME'])
        assert not any(key.startswith('CLAUDE') for key in os.environ)
        if '--remote-control' in sys.argv:
            assert os.isatty(0)
            print("error: unknown option '--remote-control'",flush=True)
            sys.exit(1)
        assert not os.isatty(0)
        for line in sys.stdin:
            message=json.loads(line)
            if message.get('type')!='user': continue
            with (home/'fallback.jsonl').open('a') as out: out.write(line)
            print(json.dumps({'type':'assistant','message':{'content':[{'type':'text','text':'Fallback answer'}]}}),flush=True)
            print(json.dumps({'type':'result','session_id':'fallback-session'}),flush=True)
        """#
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let model = NativeChatModel(transport: ChatRemoteTransport(workspace: ChatWorkspace(home: root)), resolve: { executable })
        defer { model.disconnect() }
        model.draft = "Fallback over real pipes"; model.sendDraft()
        try await waitUntil { model.entries.contains { $0.text == "Fallback answer" } && !model.busy }
        XCTAssertTrue(model.remoteControlStatus == "Phone access unavailable")
        XCTAssertNil(model.phoneURL)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("fallback.jsonl")), try ChatWire.user("Fallback over real pipes"))
    }

    @MainActor
    func testPTYPermissionAllowOnceDenyAndUnknownMenuNeverPersistApproval() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let terminal = RemoteFixtureTransport()
        let remote = ChatRemoteTransport(workspace: ChatWorkspace(home: root), terminal: terminal)
        let permissions = PermissionCenter(home: root)
        let model = NativeChatModel(transport: remote, permissionTimeout: 30_000_000, permissions: permissions, resolve: { URL(fileURLWithPath: "/fixture/claude") })
        defer { model.disconnect() }
        model.draft = "Permission fixture"; model.sendDraft()
        terminal.continuation?.yield(.bytes(Data("/remote-control is active https://claude.ai/code/session_permission\n".utf8)))
        try await waitUntil { model.phoneURL != nil }
        let menu = "Do you want to proceed?\n  1. Yes\n  2. Yes, always allow\n  3. No\n"
        // Split the menu before its deny option: no partial prompt can approve.
        terminal.continuation?.yield(.bytes(Data("Do you want to proceed?\n  1. Yes\n".utf8)))
        await Task.yield()
        XCTAssertTrue(permissions.pending.isEmpty)
        terminal.continuation?.yield(.bytes(Data("  2. Yes, always allow\n  3. No\n".utf8)))
        try await waitUntil { !permissions.pending.isEmpty }
        let id = try XCTUnwrap(permissions.pending.first?.id)
        permissions.userClicked(id, choice: .once); permissions.userClicked(id, choice: .once)
        XCTAssertEqual(terminal.writes.filter { $0 == Data("1\r".utf8) }.count, 1)
        terminal.continuation?.yield(.bytes(Data((menu + "Esc to cancel").utf8)))
        try await waitUntil { !permissions.pending.isEmpty }
        let deny = try XCTUnwrap(permissions.pending.first?.id)
        permissions.userClicked(deny, choice: .deny)
        XCTAssertEqual(terminal.writes.last, Data("3\r".utf8))
        // A future menu with no one-shot approval fails closed with Escape.
        terminal.continuation?.yield(.bytes(Data("Do you want to allow future access?\n  1. Always allow\nEsc to cancel".utf8)))
        try await waitUntil { !permissions.pending.isEmpty }
        let unknown = try XCTUnwrap(permissions.pending.first)
        XCTAssertEqual(unknown.canAllowOnce, false)
        permissions.userClicked(unknown.id, choice: .once)
        XCTAssertNotEqual(terminal.writes.last, Data("1\r".utf8))
        try await waitUntil { terminal.writes.last == Data([27]) }
        XCTAssertFalse(terminal.writes.contains(Data("2\r".utf8)))
        XCTAssertTrue(permissions.pending.isEmpty)
    }

    /// The sender's message shows the moment it is sent on the real (remote) transport, the CLI's echo
    /// takes that row over instead of adding a second, and a failed send keeps it with Retry.
    @MainActor
    func testASentMessageShowsAtOnceAndStaysOnFailureWithRetry() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let terminal = RemoteFixtureTransport()
        let workspace = ChatWorkspace(home: root)
        let model = NativeChatModel(transport: ChatRemoteTransport(workspace: workspace, terminal: terminal), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        defer { model.disconnect() }
        model.draft = "Hello from the fixture"; model.sendDraft()
        XCTAssertEqual(model.entries.filter { $0.kind == .user }.map(\.text), ["Hello from the fixture"], "Visible before Claude answers")
        XCTAssertNil(model.failedPrompt)
        let echo = try ChatWire.line(["uuid": "echo-uuid", "type": "user", "sessionId": "fixture-session", "message": ["content": "Hello from the fixture"]])
        model.receiveTranscript(echo)
        XCTAssertEqual(model.entries.filter { $0.kind == .user }.map(\.id), ["echo-uuid"], "The CLI's echo takes the row over, never a second row")
        model.receiveTranscript(echo)
        XCTAssertEqual(model.entries.filter { $0.kind == .user }.count, 1)
        // A send that cannot reach Claude keeps the message and offers Retry.
        let broken = NativeChatModel(transport: FailingFixtureTransport(), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        broken.draft = "Will not arrive"; broken.sendDraft()
        XCTAssertEqual(broken.entries.filter { $0.kind == .user }.map(\.text), ["Will not arrive"])
        XCTAssertEqual(broken.failedPrompt, "Will not arrive")
        XCTAssertFalse(broken.busy)
        broken.retry()
        XCTAssertEqual(broken.entries.filter { $0.kind == .user }.count, 1, "Retry resends without a second copy")
        XCTAssertEqual(broken.failedPrompt, "Will not arrive", "Still failing, still offered")
        let view = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Chat/NativeChatView.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains("EventButton(id: \"NativeChatView.retry\""))
    }

    @MainActor
    func testTranscriptRevisionsToolsAndResumeReplayDoNotDuplicateRows() throws {
        let model = NativeChatModel(transport: RemoteFixtureTransport(), resolve: { nil })
        func record(_ uuid: String, _ role: String, _ content: Any, stop: String? = nil) throws -> Data {
            var message: [String: Any] = ["content": content]
            if let stop { message["stop_reason"] = stop }
            return try ChatWire.line(["uuid": uuid, "type": role, "sessionId": "fixture-session", "message": message])
        }
        let phone = try record("phone", "user", "Phone turn")
        let partial = try record("assistant", "assistant", [["type": "text", "text": "Partial"]])
        let revision = try record("assistant", "assistant", [["type": "text", "text": "Partial completed"]])
        let tool = try record("tool-message", "assistant", [["type": "tool_use", "id": "read", "name": "Read", "input": ["file_path": "/fixture/public"]]])
        let result = try record("tool-result", "user", [["type": "tool_result", "tool_use_id": "read", "content": "Fixture content"]])
        let final = try record("final", "assistant", [["type": "text", "text": "Done"]], stop: "end_turn")
        model.receiveTranscript(phone + partial)
        XCTAssertTrue(model.busy)
        model.receiveTranscript(revision + tool + result + final)
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.entries.first { $0.id == "assistant" }?.text, "Partial completed")
        XCTAssertEqual(model.entries.first { $0.id == "read" }?.text, "Read · done")
        let rows = model.entries
        model.receiveTranscript(phone + revision + tool + result + final)
        XCTAssertEqual(model.entries, rows)
        XCTAssertEqual(model.entries.filter { $0.kind == .user }.count, 1)
    }

    @MainActor
    func testPhonePermissionResolutionWithdrawsSharedCard() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let terminal = RemoteFixtureTransport()
        let workspace = ChatWorkspace(home: root)
        let remote = ChatRemoteTransport(workspace: workspace, terminal: terminal)
        let permissions = PermissionCenter(home: root)
        let model = NativeChatModel(transport: remote, permissionTimeout: 1_000_000_000, permissions: permissions, resolve: { URL(fileURLWithPath: "/fixture/claude") })
        defer { model.disconnect() }
        model.draft = "Permission from phone fixture"; model.sendDraft()
        terminal.continuation?.yield(.bytes(Data("/remote-control is active https://claude.ai/code/session_phone_permission\n".utf8)))
        try await waitUntil { model.sessionID != nil }
        let transcript = workspace.transcript(session: try XCTUnwrap(model.sessionID))
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        terminal.continuation?.yield(.bytes(Data("Do you want to proceed?\n  1. Yes\n  2. No\n".utf8)))
        try await waitUntil { !permissions.pending.isEmpty }
        let id = try XCTUnwrap(permissions.pending.first?.id)
        let result = try ChatWire.line(["uuid": "phone-resolution", "type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "fixture", "content": "Allowed on phone"]]]])
        try result.write(to: transcript)
        try await waitUntil { permissions.pending.isEmpty }
        let count = terminal.writes.count
        permissions.userClicked(id, choice: .once)
        XCTAssertEqual(terminal.writes.count, count)
        XCTAssertFalse(permissions.prompts.contains { $0.id == id })
    }

    @MainActor
    func testSplitRemoteURLWaitsForTerminatorAndStartupEscapeDoesNotFallback() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let terminal = RemoteFixtureTransport(), fallback = RemoteFixtureTransport()
        let remote = ChatRemoteTransport(workspace: ChatWorkspace(home: root), terminal: terminal, fallback: fallback)
        let model = NativeChatModel(transport: remote, resolve: { URL(fileURLWithPath: "/fixture/claude") })
        defer { model.disconnect() }
        model.draft = "Split URL fixture"; model.sendDraft()
        terminal.continuation?.yield(.bytes(Data("/remote-control is active https://claude.ai/code/session_split".utf8)))
        await Task.yield()
        XCTAssertNil(model.phoneURL)
        XCTAssertTrue(terminal.writes.isEmpty)
        terminal.continuation?.yield(.bytes(Data("_complete\n".utf8)))
        try await waitUntil { model.phoneURL != nil }
        XCTAssertEqual(model.phoneURL?.absoluteString, "https://claude.ai/code/session_split_complete")
        XCTAssertEqual(terminal.writes.count, 1)
        model.newConversation()
        model.draft = "Cancel during setup"; model.sendDraft()
        model.interrupt()
        try await waitUntil { !model.busy }
        XCTAssertTrue(fallback.arguments.isEmpty)
        XCTAssertTrue(fallback.writes.isEmpty)
        XCTAssertEqual(terminal.writes.count, 1)
    }

    @MainActor
    func testAssistantAndDurationCompletionAdvanceQueueOnlyOncePerUserUUID() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let terminal = RemoteFixtureTransport()
        let model = NativeChatModel(transport: ChatRemoteTransport(workspace: ChatWorkspace(home: root), terminal: terminal), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        defer { model.disconnect() }
        model.draft = "One"; model.sendDraft()
        model.draft = "Two"; model.sendDraft()
        model.draft = "Three"; model.sendDraft()
        terminal.continuation?.yield(.bytes(Data("/remote-control is active https://claude.ai/code/session_queue\n".utf8)))
        try await waitUntil { terminal.writes.count == 1 }
        func turn(_ id: String, text: String) throws -> Data {
            try ChatWire.line(["type": "user", "uuid": "user-" + id, "message": ["content": text]]) +
            ChatWire.line(["type": "assistant", "uuid": "answer-" + id, "message": ["content": [["type": "text", "text": "Answer"]], "stop_reason": "end_turn"]]) +
            ChatWire.line(["type": "system", "subtype": "turn_duration", "uuid": "duration-" + id])
        }
        model.receiveTranscript(try turn("one", text: "One"))
        XCTAssertEqual(terminal.writes.count, 2)
        XCTAssertEqual(model.queued, ["Three"])
        XCTAssertTrue(model.busy)
        model.receiveTranscript(try turn("two", text: "Two"))
        XCTAssertEqual(terminal.writes.count, 3)
        XCTAssertTrue(model.queued.isEmpty)
        XCTAssertTrue(model.busy)
        model.receiveTranscript(try turn("three", text: "Three"))
        XCTAssertEqual(terminal.writes.count, 3)
        XCTAssertFalse(model.busy)
    }


    /// Live failure, 7 Dec: the PTY start-up created the session, then the stream-json
    /// fallback reused --session-id and the CLI exited 1 ("Session ID … is already in use").
    @MainActor
    func testFallbackResumesASessionThePTYAlreadyCreated() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let workspace = ChatWorkspace(home: root)
        let terminal = RemoteFixtureTransport(), fallback = RemoteFixtureTransport()
        let remote = ChatRemoteTransport(workspace: workspace, terminal: terminal, fallback: fallback)
        let model = NativeChatModel(transport: remote, resolve: { URL(fileURLWithPath: "/fixture/claude") })
        defer { model.disconnect() }
        model.draft = "Testing 123"; model.sendDraft()
        let index = try XCTUnwrap(terminal.arguments.firstIndex(of: "--session-id"))
        let session = terminal.arguments[index + 1]
        let transcript = workspace.transcript(session: session)
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: transcript)
        terminal.continuation?.yield(.exited(1))
        try await waitUntil { fallback.writes.count == 1 }
        XCTAssertFalse(fallback.arguments.contains("--session-id"), "\(fallback.arguments)")
        let resume = try XCTUnwrap(fallback.arguments.firstIndex(of: "--resume"))
        XCTAssertEqual(fallback.arguments[resume + 1], session)
    }

    /// A failed exit tells the user the CLI's own reason in the reply bubble, keeps the message and offers Retry.
    @MainActor
    func testAFailedExitShowsTheCLIReasonOverRealPipes() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("fake-in-use")
        try Data("#!/bin/sh\necho 'Error: Session ID fixture is already in use.' >&2\nexit 1\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let model = NativeChatModel(transport: ChatProcessTransport(environment: ChatEnvironment.clean(home: root)), resolve: { executable })
        defer { model.disconnect() }
        model.draft = "Testing 123"; model.sendDraft()
        try await waitUntil { !model.busy }
        XCTAssertEqual(model.status, "Claude stopped: Error: Session ID fixture is already in use.")
        XCTAssertEqual(model.failedPrompt, "Testing 123")
        XCTAssertNil(model.activity)
        XCTAssertEqual(model.entries.filter { $0.kind == .user }.map(\.text), ["Testing 123"])
    }

    /// The reply bubble says Sending, then Thinking, then the tool in plain words, then streams text.
    @MainActor
    func testTheReplyBubbleShowsSendingThinkingToolThenText() async throws {
        let transport = RemoteFixtureTransport()
        let model = NativeChatModel(transport: transport, resolve: { URL(fileURLWithPath: "/fixture/claude") })
        defer { model.disconnect() }
        model.draft = "Find the map labels"; model.sendDraft()
        XCTAssertEqual(model.activity, "Sending")
        func send(_ object: [String: Any]) async throws {
            transport.continuation?.yield(.bytes(try ChatWire.line(object)))
            try await SafeSleep.sleep(nanoseconds: 30_000_000)
        }
        try await send(["type": "system", "subtype": "init", "session_id": "s"])
        XCTAssertEqual(model.activity, "Thinking")
        try await send(["type": "assistant", "message": ["content": [["type": "tool_use", "id": "t1", "name": "Grep", "input": ["pattern": "label"]]]]])
        XCTAssertEqual(model.activity, "Searching for “label”")
        try await send(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "t1", "content": "ok"]]]])
        XCTAssertEqual(model.activity, "Thinking")
        try await send(["type": "stream_event", "event": ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Found it"]]])
        XCTAssertNil(model.activity)
        XCTAssertEqual(model.entries.last?.text, "Found it")
        try await send(["type": "result", "session_id": "s"])
        XCTAssertFalse(model.busy); XCTAssertNil(model.activity)
    }

    func testToolActivityPrefersTheDescriptionAndNeverLeaksAShellCommand() {
        XCTAssertEqual(ChatToolActivity.describe(name: "Bash", input: ["command": "swift test", "description": "Run the chat tests"]), "Run the chat tests")
        XCTAssertEqual(ChatToolActivity.describe(name: "Bash", input: ["command": "API_KEY=fixture-secret /usr/bin/curl https://x"]), "Running curl")
        XCTAssertEqual(ChatToolActivity.describe(name: "Read", input: ["file_path": "/a/b/NativeChatView.swift"]), "Reading NativeChatView.swift")
        XCTAssertEqual(ChatToolActivity.describe(name: "SendMessage", input: ["to": "test-session"]), "Messaging test-session")
        XCTAssertEqual(ChatToolActivity.describe(name: "mcp__claude-artifacts__publish_version", input: [:]), "Updating Claude Artifacts")
        XCTAssertEqual(ChatToolActivity.describe(name: "mcp__1a2b3c4d-0001-4aaa-8bbb-000000000001__notion-fetch", input: [:]), "Reading Notion")
        for name in ["Bash", "Read", "Edit", "Write", "Grep", "Glob", "WebFetch", "WebSearch", "Task", "Agent", "Unknown"] {
            let line = ChatToolActivity.describe(name: name, input: [:])
            XCTAssertNotEqual(line, "Running a command"); XCTAssertNotEqual(line, name); XCTAssertFalse(line.isEmpty)
        }
    }

    /// Live failure, 7 Dec: the installed permission helper was missing, so Claude exited 1
    /// at its first tool call. The chat now uses the copy inside the app.
    func testPermissionHelperFallsBackToTheCopyInsideTheApp() throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("Resources")
        let helper = bundle.appendingPathComponent("claude-integration/scripts/pulsar-permissions")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let cwd = URL(fileURLWithPath: "/fixture/cwd")
        let args = ChatWire.permissionArguments(session: "s", cwd: cwd, home: root, environment: [:], bundled: bundle)
        XCTAssertEqual(Array(args.prefix(3)), ["--permission-prompt-tool", "mcp__pulsar_permissions__approve", "--mcp-config"])
        XCTAssertTrue(args[3].contains(helper.path.replacingOccurrences(of: "/", with: "\\/")) || args[3].contains(helper.path), args[3])
        // An installed helper still wins.
        let installed = root.appendingPathComponent(".claude/skills/pulsar/scripts/pulsar-permissions")
        try FileManager.default.createDirectory(at: installed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: installed)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: installed.path)
        XCTAssertEqual(ChatWire.permissionArguments(session: "s", cwd: cwd, home: root, environment: [:], bundled: bundle),
                       PermissionBridge.arguments(session: "s", name: "Pulsar", cwd: cwd, home: root, environment: [:], bundled: bundle, layoutTools: true))
        let diagnostics = ChatDiagnostics()
        diagnostics.append(Data(("Error: MCP tool mcp__pulsar_permissions__approve (passed via --permission-prompt-tool) not found. Available MCP tools: " + String(repeating: "mcp__x__tool, ", count: 600) + "\n").utf8))
        XCTAssertTrue(try XCTUnwrap(diagnostics.reason).hasPrefix("Error: MCP tool mcp__pulsar_permissions__approve"))
        XCTAssertEqual(NativeChatModel.exitReason("Error: MCP tool mcp__pulsar_permissions__approve (passed via --permission-prompt-tool) not found. Available MCP tools: a, b"),
                       "Claude couldn’t reach Orbit’s permission helper. Open Settings and run Set up Claude Code.")
    }
}

// MARK: - Permission helper resolver

/// Live failure, 7 Dec: the MCP config named a helper Setup had never installed, so Claude
/// reported a spawn failure and exited 1 at its first tool call.
final class PermissionBridgeTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("permission-bridge-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    @discardableResult
    private func helper(at url: URL, mode: Int = 0o700) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }
    private func installed(_ config: URL) -> URL { config.appendingPathComponent("skills/pulsar/scripts/pulsar-permissions") }
    private func bundled(_ resources: URL) -> URL { resources.appendingPathComponent("claude-integration/scripts/pulsar-permissions") }
    private let cwd = URL(fileURLWithPath: "/fixture/cwd")

    /// The command inside --mcp-config, after checking the config's exact shape.
    private func command(_ args: [String], file: StaticString = #filePath, line: UInt = #line) throws -> String {
        XCTAssertEqual(args.count, 4, file: file, line: line)
        XCTAssertEqual(Array(args.prefix(3)), ["--permission-prompt-tool", "mcp__pulsar_permissions__approve", "--mcp-config"], file: file, line: line)
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(args[3].utf8)) as? [String: Any])
        let servers = try XCTUnwrap(config["mcpServers"] as? [String: Any])
        XCTAssertEqual(Array(servers.keys), ["pulsar_permissions"], file: file, line: line)
        let server = try XCTUnwrap(servers["pulsar_permissions"] as? [String: Any])
        XCTAssertEqual(Set(server.keys), ["command", "args"], file: file, line: line)
        XCTAssertEqual(server["args"] as? [String], ["--session", "s", "--name", "Pulsar", "--cwd", "/fixture/cwd"], file: file, line: line)
        let command = try XCTUnwrap(server["command"] as? String)
        XCTAssertNotEqual(command, "stdio", file: file, line: line)
        XCTAssertTrue(command.hasPrefix("/"), file: file, line: line)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: command), "the config never names a missing command: \(command)", file: file, line: line)
        return command
    }

    func testInstalledCopyWinsOverTheAppCopy() throws {
        let home = try root(), resources = home.appendingPathComponent("Resources")
        let app = try helper(at: bundled(resources))
        let setup = try helper(at: installed(home.appendingPathComponent(".claude")))
        let args = ChatWire.permissionArguments(session: "s", cwd: cwd, home: home, environment: [:], bundled: resources)
        XCTAssertEqual(try command(args), setup.path)
        XCTAssertNotEqual(setup.path, app.path)
        XCTAssertEqual(args, PermissionBridge.arguments(session: "s", name: "Pulsar", cwd: cwd, home: home, environment: [:], bundled: resources, layoutTools: true),
                       "the chat and the sessions Orbit starts share one resolver")
    }

    func testAppCopyIsUsedWhenSetupNeverInstalledOne() throws {
        let home = try root(), resources = home.appendingPathComponent("Resources")
        let app = try helper(at: bundled(resources))
        // A non-executable installed file is not a helper.
        try helper(at: installed(home.appendingPathComponent(".claude")), mode: 0o600)
        XCTAssertEqual(try command(PermissionBridge.arguments(session: "s", name: "Pulsar", cwd: cwd, home: home, environment: [:], bundled: resources)), app.path)
    }

    func testNoHelperMeansNoPermissionFlagsAtAll() throws {
        let home = try root(), resources = home.appendingPathComponent("Resources")
        XCTAssertNil(PermissionBridge.helper(home: home, environment: [:], bundled: resources))
        XCTAssertEqual(PermissionBridge.arguments(session: "s", name: "Pulsar", cwd: cwd, home: home, environment: [:], bundled: resources), [])
        XCTAssertEqual(PermissionBridge.arguments(session: "s", name: "Pulsar", cwd: cwd, home: home, environment: [:], bundled: nil), [])
        XCTAssertEqual(ChatWire.permissionArguments(session: "s", cwd: cwd, home: home, environment: [:], bundled: resources), [])
    }

    func testMainConfigDirectoryHonoursCLAUDE_CONFIG_DIRButNotAnOrbitAccountFolder() throws {
        let home = try root()
        let main = home.appendingPathComponent("custom-claude")
        let custom = try helper(at: installed(main))
        let env = ["CLAUDE_CONFIG_DIR": main.path]
        XCTAssertEqual(PermissionBridge.configDirectory(home: home, environment: env).path, main.path)
        XCTAssertEqual(try command(PermissionBridge.arguments(session: "s", name: "Pulsar", cwd: cwd, home: home, environment: env, bundled: nil)), custom.path)

        let account = home.appendingPathComponent("Library/Application Support/Pulsar/accounts/work")
        try helper(at: installed(account))
        let fallback = try helper(at: installed(home.appendingPathComponent(".claude")))
        for path in [account.path, account.path + "/", home.appendingPathComponent("Library/Application Support/Pulsar/accounts").path] {
            XCTAssertEqual(PermissionBridge.configDirectory(home: home, environment: ["CLAUDE_CONFIG_DIR": path]).path,
                           home.appendingPathComponent(".claude").path, path)
        }
        XCTAssertEqual(try command(PermissionBridge.arguments(session: "s", name: "Pulsar", cwd: cwd, home: home,
                                                              environment: ["CLAUDE_CONFIG_DIR": account.path], bundled: nil)), fallback.path)
        XCTAssertEqual(PermissionBridge.configDirectory(home: home, environment: ["CLAUDE_CONFIG_DIR": ""]).path, home.appendingPathComponent(".claude").path)
    }

    /// The shipped helper is executable in the source tree, so a built app carries a usable copy.
    func testShippedHelperIsExecutable() {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/claude-integration/scripts/pulsar-permissions")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: script.path), script.lastPathComponent)
    }
}

// MARK: - Image attach

@MainActor
private final class ImageChatTransport: ChatTransport {
    var writes: [[String: Any]] = []
    var starts: [[String]] = []
    var continuation: AsyncStream<ChatTransportEvent>.Continuation?
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        starts.append(arguments)
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        self.continuation = continuation
        return stream
    }
    func write(_ data: Data) throws { writes.append(try JSONSerialization.jsonObject(with: data) as! [String: Any]) }
    func interrupt() throws {}
    func stop() { continuation?.finish() }
    func send(_ object: [String: Any]) throws { continuation?.yield(.bytes(try ChatWire.line(object))) }
}

final class ChatImageAttachTests: XCTestCase {
    // MARK: Fixtures

    /// A gradient (or noise) bitmap encoded as the given type. Fixture pixels only.
    private func image(width: Int, height: Int, type: UTType, noise: Bool = false) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        if noise, let pixels = context.data {
            var generator = SystemRandomNumberGenerator()
            let bytes = pixels.bindMemory(to: UInt8.self, capacity: context.bytesPerRow * height)
            for index in 0..<(context.bytesPerRow * height) { bytes[index] = index % 4 == 3 ? 255 : UInt8.random(in: 0...255, using: &generator) }
        } else {
            let colours = [CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1), CGColor(red: 0.95, green: 0.6, blue: 0.2, alpha: 1)]
            let gradient = try XCTUnwrap(CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colours as CFArray, locations: [0, 1]))
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.85))
            context.fill(CGRect(x: width / 8, y: height / 3, width: width * 3 / 4, height: height / 6))
        }
        let cgImage = try XCTUnwrap(context.makeImage())
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }
    private func chatImage(_ width: Int = 320, _ height: Int = 200) throws -> ChatImage {
        try XCTUnwrap(ChatImageAttach.prepare(try image(width: width, height: height, type: .png)))
    }
    private func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chat-image-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    @MainActor private func model(_ transport: ImageChatTransport) throws -> NativeChatModel {
        let home = try temp()
        return NativeChatModel(transport: transport, cwd: home, accounts: ClaudeAccounts(home: home),
                               permissions: PermissionCenter(home: home), resolve: { URL(fileURLWithPath: "/fixture/claude") })
    }
    private func content(_ wire: [String: Any]?) -> Any? { (wire?["message"] as? [String: Any])?["content"] }

    // MARK: Preparing images

    func testAcceptedImagesPassThroughAndOthersBecomePNG() throws {
        let png = try image(width: 120, height: 80, type: .png)
        let kept = try XCTUnwrap(ChatImageAttach.prepare(png))
        XCTAssertEqual(kept.mediaType, "image/png"); XCTAssertEqual(kept.data, png, "an accepted image is sent byte for byte")
        XCTAssertEqual(kept.pixelSize, CGSize(width: 120, height: 80))
        XCTAssertEqual(try XCTUnwrap(ChatImageAttach.prepare(try image(width: 120, height: 80, type: .jpeg))).mediaType, "image/jpeg")
        XCTAssertEqual(try XCTUnwrap(ChatImageAttach.prepare(try image(width: 120, height: 80, type: .gif))).mediaType, "image/gif")
        // Screenshots reach the pasteboard as TIFF; photos are often HEIC.
        for type in [UTType.tiff, .heic, .bmp] {
            let source = try image(width: 120, height: 80, type: type)
            let converted = try XCTUnwrap(ChatImageAttach.prepare(source), type.identifier)
            XCTAssertEqual(converted.mediaType, "image/png", type.identifier)
            XCTAssertEqual(ChatImageAttach.mediaType(of: converted.data), "image/png", type.identifier)
        }
        XCTAssertNil(ChatImageAttach.prepare(Data("not an image".utf8)))
        // Tiny images convert too (a 30 px TIFF once came back nil).
        XCTAssertEqual(try XCTUnwrap(ChatImageAttach.prepare(try image(width: 30, height: 20, type: .tiff))).pixelSize, CGSize(width: 30, height: 20))
        XCTAssertEqual(ChatImageAttach.mediaType(of: Data("RIFF\0\0\0\0WEBPVP8 ".utf8)), "image/webp")
    }

    func testLargeImagesAreScaledToTwoThousandPixelsAndFiveMegabytes() throws {
        let wide = try XCTUnwrap(ChatImageAttach.prepare(try image(width: 3_000, height: 1_500, type: .png)))
        XCTAssertEqual(wide.pixelSize, CGSize(width: 2_000, height: 1_000))
        XCTAssertEqual(wide.mediaType, "image/png")
        // Noise does not compress: its PNG is far over the limit, so it must shrink or become JPEG.
        let noise = try image(width: 1_900, height: 1_900, type: .png, noise: true)
        XCTAssertGreaterThan(noise.count, ChatImageAttach.maxBytes)
        let fitted = try XCTUnwrap(ChatImageAttach.prepare(noise))
        XCTAssertLessThanOrEqual(fitted.data.count, ChatImageAttach.maxBytes)
        XCTAssertLessThanOrEqual(fitted.data.base64EncodedString().utf8.count, 5 * 1_024 * 1_024)
        XCTAssertLessThanOrEqual(max(fitted.pixelSize.width, fitted.pixelSize.height), 2_000)
        XCTAssertNotNil(ChatImageAttach.mediaType(of: fitted.data))
    }

    // MARK: Wire

    func testUserMessageWithImagesHasTheExactContentShape() throws {
        let first = try chatImage(40, 30), second = try XCTUnwrap(ChatImageAttach.prepare(try image(width: 40, height: 30, type: .jpeg)))
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: try ChatWire.user("What is this?", images: [first, second])) as? NSDictionary)
        let expected: NSDictionary = ["type": "user", "parent_tool_use_id": NSNull(), "message": ["role": "user", "content": [
            ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": first.data.base64EncodedString()]],
            ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": second.data.base64EncodedString()]],
            ["type": "text", "text": "What is this?"]]]]
        XCTAssertEqual(wire, expected)
        // Image only: no empty text block.
        let only = try XCTUnwrap(JSONSerialization.jsonObject(with: try ChatWire.user("", images: [first])) as? [String: Any])
        XCTAssertEqual((content(only) as? [[String: Any]])?.map { $0["type"] as? String }, ["image"])
        // Text only is unchanged: a plain string.
        XCTAssertEqual(try ChatWire.user("Hi", images: []), try ChatWire.user("Hi"))
        XCTAssertEqual(content(try JSONSerialization.jsonObject(with: try ChatWire.user("Hi")) as? [String: Any]) as? String, "Hi")
    }

    // MARK: Model

    @MainActor
    func testSendTakesTheStripImagesAndTheQueueKeepsItsOwn() async throws {
        let transport = ImageChatTransport(), model = try model(transport)
        defer { model.disconnect() }
        let a = try chatImage(), b = try chatImage()
        model.attach([a, b])
        XCTAssertEqual(model.pendingImages.map(\.id), [a.id, b.id])
        model.draft = "Compare these"; model.sendDraft()
        XCTAssertTrue(model.pendingImages.isEmpty, "sending clears the strip")
        let blocks = try XCTUnwrap(content(transport.writes.last) as? [[String: Any]])
        XCTAssertEqual(blocks.map { $0["type"] as? String }, ["image", "image", "text"])
        XCTAssertEqual(model.entries.last?.kind, .user)
        XCTAssertEqual(model.entries.last?.images.map(\.id), [a.id, b.id], "the bubble shows what was sent")

        // While busy: an image-only message queues with its image.
        let c = try chatImage()
        model.attach([c]); model.sendDraft()
        XCTAssertEqual(model.queued.count, 1); XCTAssertTrue(model.pendingImages.isEmpty)
        try transport.send(["type": "result", "session_id": "s"])
        try await SafeSleep.sleep(nanoseconds: 50_000_000)
        let queued = try XCTUnwrap(content(transport.writes.last) as? [[String: Any]])
        XCTAssertEqual(queued.count, 1)
        XCTAssertEqual((queued.first?["source"] as? [String: Any])?["data"] as? String, c.data.base64EncodedString())
        XCTAssertEqual(model.entries.last?.images.map(\.id), [c.id])

        // At most ten per message; remove takes one out.
        model.attach((0..<12).map { _ in a })
        XCTAssertEqual(model.pendingImages.count, ChatImageAttach.maxCount)
        model.removeImage(a.id)
        XCTAssertTrue(model.pendingImages.isEmpty, "the same image id is removed everywhere")
        model.attach([b]); model.removeImage(b.id)
        XCTAssertTrue(model.pendingImages.isEmpty)
    }

    @MainActor
    func testRetryAfterAFailedExitResendsTheImages() async throws {
        let transport = ImageChatTransport(), model = try model(transport)
        defer { model.disconnect() }
        let image = try chatImage()
        model.attach([image]); model.draft = "Read this"; model.sendDraft()
        transport.continuation?.yield(.exited(1))
        try await SafeSleep.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(model.failedPrompt, "Read this")
        model.retry()
        let blocks = try XCTUnwrap(content(transport.writes.last) as? [[String: Any]])
        XCTAssertEqual(blocks.map { $0["type"] as? String }, ["image", "text"])
        XCTAssertEqual(model.entries.filter { $0.kind == .user }.count, 1, "retry does not add a second row")
    }

    /// Live failure, 7 Dec: a tool call failed and Claude exited 1. The footer says why and
    /// the next message resumes the same conversation.
    @MainActor
    func testFailedToolThenFailedExitKeepsTheSessionResumable() async throws {
        let transport = ImageChatTransport(), model = try model(transport)
        defer { model.disconnect() }
        model.draft = "List the folder"; model.sendDraft()
        try transport.send(["type": "system", "subtype": "init", "session_id": "fixture-session"])
        try transport.send(["type": "assistant", "message": ["content": [["type": "tool_use", "id": "t1", "name": "Bash", "input": ["command": "ls"]]]]])
        try transport.send(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "t1", "is_error": true, "content": "Permission denied"]]]])
        transport.continuation?.yield(.failed("Error: fixture failure after a tool"))
        transport.continuation?.yield(.exited(1))
        try await SafeSleep.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(model.entries.first { $0.id == "t1" }?.text, "Bash · failed")
        XCTAssertEqual(model.status, "Claude stopped: Error: fixture failure after a tool")
        XCTAssertEqual(model.failedPrompt, "List the folder")
        XCTAssertFalse(model.busy)
        model.draft = "Try again"; model.sendDraft()
        XCTAssertEqual(transport.starts.count, 2)
        let resume = try XCTUnwrap(transport.starts.last)
        XCTAssertEqual(resume[try XCTUnwrap(resume.firstIndex(of: "--resume")) + 1], "fixture-session")
        XCTAssertFalse(resume.contains("--session-id"))

        // A failed exit after the turn finished still says why, and still resumes.
        try transport.send(["type": "result", "session_id": "fixture-session"])
        try await SafeSleep.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(model.busy)
        transport.continuation?.yield(.failed("Error: fixture exit after the turn"))
        transport.continuation?.yield(.exited(1))
        try await SafeSleep.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(model.status, "Claude stopped: Error: fixture exit after the turn. Send to resume.")
        XCTAssertNil(model.failedPrompt, "the finished turn is not offered for retry")
        model.draft = "Third"; model.sendDraft()
        XCTAssertEqual(transport.starts.count, 3)
        XCTAssertTrue(try XCTUnwrap(transport.starts.last).contains("fixture-session"))
    }

    @MainActor
    func testHeaderNamesTheCLIChatAndAccount() throws {
        let transport = ImageChatTransport(), model = try model(transport)
        XCTAssertEqual(model.headerLine, "CLI chat · Main")
        XCTAssertFalse(model.usesPhoneTransport)
        model.disconnect()
        XCTAssertEqual(model.headerLine, "CLI chat · Main", "a paused chat still names itself, not phone access")
        let home = try temp()
        let phone = NativeChatModel(transport: ChatRemoteTransport(workspace: ChatWorkspace(home: home, account: .default)), cwd: home,
                                    accounts: ClaudeAccounts(home: home), permissions: PermissionCenter(home: home), resolve: { nil })
        XCTAssertTrue(phone.usesPhoneTransport)
        XCTAssertEqual(phone.headerLine, UserFacingText.line(phone.remoteControlStatus))
    }

    // MARK: Paste and drop

    @MainActor
    func testPasteAttachesImagesButLeavesTextToTheTextView() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("chat-image-test-" + UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        var attached: [ChatImage] = []
        let view = ChatComposerTextView()
        view.attachImages = { attached += $0 }
        // A screenshot copied to the clipboard: PNG and TIFF, no text.
        pasteboard.clearContents()
        pasteboard.setData(try image(width: 64, height: 48, type: .png), forType: .png)
        pasteboard.setData(try image(width: 64, height: 48, type: .tiff), forType: .tiff)
        XCTAssertTrue(view.pasteImages(from: pasteboard))
        XCTAssertEqual(attached.map(\.mediaType), ["image/png"])
        // TIFF only becomes PNG.
        pasteboard.clearContents(); pasteboard.setData(try image(width: 64, height: 48, type: .tiff), forType: .tiff)
        XCTAssertTrue(view.pasteImages(from: pasteboard))
        XCTAssertEqual(attached.last?.mediaType, "image/png")
        // Text pastes as text.
        pasteboard.clearContents(); pasteboard.setString("plain words", forType: .string)
        XCTAssertFalse(view.pasteImages(from: pasteboard))
        // A copied image file: the file, not its icon.
        let file = try temp().appendingPathComponent("photo.jpg")
        try image(width: 90, height: 60, type: .jpeg).write(to: file)
        pasteboard.clearContents(); pasteboard.writeObjects([file as NSURL])
        XCTAssertTrue(view.pasteImages(from: pasteboard))
        XCTAssertEqual(attached.last?.mediaType, "image/jpeg"); XCTAssertEqual(attached.last?.pixelSize, CGSize(width: 90, height: 60))
        XCTAssertEqual(attached.count, 3)
    }

    @MainActor
    func testDroppedFilesAndImageDataAttach() async throws {
        let transport = ImageChatTransport(), model = try model(transport)
        let file = try temp().appendingPathComponent("drop.png")
        try image(width: 50, height: 50, type: .png).write(to: file)
        let data = NSItemProvider(item: try image(width: 30, height: 30, type: .tiff) as NSData, typeIdentifier: UTType.tiff.identifier)
        XCTAssertFalse(NativeChatView.drop([NSItemProvider(object: "words" as NSString)], into: model))
        func waitFor(_ count: Int) async throws {
            let deadline = Date().addingTimeInterval(3)
            while model.pendingImages.count < count && Date() < deadline { try await SafeSleep.sleep(nanoseconds: 20_000_000) }
        }
        XCTAssertTrue(NativeChatView.drop([NSItemProvider(object: file as NSURL)], into: model))
        try await waitFor(1)
        XCTAssertEqual(model.pendingImages.map(\.pixelSize), [CGSize(width: 50, height: 50)], "a dropped file attaches")
        XCTAssertTrue(NativeChatView.drop([data], into: model))
        try await waitFor(2)
        XCTAssertEqual(model.pendingImages.map(\.pixelSize), [CGSize(width: 50, height: 50), CGSize(width: 30, height: 30)], "dropped image data attaches")
        XCTAssertEqual(Set(model.pendingImages.map(\.mediaType)), ["image/png"])
    }

    // MARK: Rendered offscreen

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func accessible(_ value: AnyObject, depth: Int = 0) -> [AnyObject] {
        guard depth < 40 else { return [] }
        return [value] + (value.accessibilityChildren?() ?? []).flatMap { accessible($0 as AnyObject, depth: depth + 1) }
    }
    private func settle(_ host: NSView) async throws {
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded(); host.window?.displayIfNeeded()
            try await SafeSleep.sleep(.milliseconds(60))
        }
    }

    /// Two turns, an image in the first bubble and one waiting in the strip. Writes PNG proof
    /// to PULSAR_CHAT_PROOF_DIR when set; otherwise only checks what is on screen.
    @MainActor
    func testChatWithImagesRendersOffscreenInLightAndDark() async throws {
        _ = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApplication.shared.accessibilityAttributeValue(enhanced)
        NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApplication.shared.accessibilitySetValue(previous, forAttribute: enhanced) }
        let transport = ImageChatTransport(), model = try model(transport)
        defer { model.disconnect() }
        model.attach([try chatImage(640, 400)])
        model.draft = "What does this screenshot show?"; model.sendDraft()
        try transport.send(["type": "stream_event", "event": ["type": "content_block_delta", "index": 0,
            "delta": ["type": "text_delta", "text": "A blue-to-orange gradient with a white bar across the middle."]]])
        try transport.send(["type": "result", "session_id": "fixture-session"])
        try await SafeSleep.sleep(nanoseconds: 50_000_000)
        model.draft = "Which colour is on the left?"; model.sendDraft()
        try transport.send(["type": "stream_event", "event": ["type": "content_block_delta", "index": 0,
            "delta": ["type": "text_delta", "text": "Blue, fading to orange on the right."]]])
        try transport.send(["type": "result", "session_id": "fixture-session"])
        try await SafeSleep.sleep(nanoseconds: 50_000_000)
        model.attach([try chatImage(300, 300)])
        model.draft = "And this one?"

        let size = CGSize(width: 720, height: 640)
        let host = NSHostingView(rootView: NativeChatView(model: model, embedded: true, previews: ChatArtifactPreviews(permitsLoading: false))
            .frame(width: size.width, height: size.height))
        host.sizingOptions = []
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.pinnedBackingScale = 1 // real size: one pixel per point
        window.contentView = host; window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        for dark in [false, true] {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await settle(host)
            let text = UISnapshotHarness.visibleText(in: window)
            XCTAssertTrue(text.contains("account: main"), text) // the header shows the account as a tag
            XCTAssertFalse(text.contains("phone access"), text)
            XCTAssertTrue(text.contains("you sent an image"), text)
            XCTAssertTrue(text.contains("1 image attached"), text)
            XCTAssertTrue(text.contains("blue, fading to orange"), text)
            XCTAssertTrue(accessible(host).contains { $0.accessibilityLabel?() == "Attach files" }) // chat-b: the attach button takes any file
            XCTAssertTrue(accessible(host).contains { $0.accessibilityLabel?() == "Remove image" })
            if let directory = ProcessInfo.processInfo.environment["PULSAR_CHAT_PROOF_DIR"], !directory.isEmpty {
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("chat-images-\(dark ? "dark" : "light").png"))
            }
        }
        // The strip's remove button works through the shipping SwiftUI button.
        let remove = try XCTUnwrap(accessible(host).first { $0.accessibilityLabel?() == "Remove image" })
        XCTAssertTrue(remove.accessibilityPerformPress?() ?? false)
        try await settle(host)
        XCTAssertTrue(model.pendingImages.isEmpty)
        XCTAssertFalse(window.isOnAnyScreen)
    }
}

@MainActor
extension NativeChatRemoteTests {
    func testPlainTerminalTurnsCursorMovesIntoSpacesSoRemoteControlIsDetected() {
        // Raw bytes from a Claude Code v2.1.345 PTY: words are separated by cursor-column moves.
        let raw = Data("/remote-control\u{1b}[19Gis\u{1b}[22Gactive\u{1b}[29G\u{b7}\u{1b}[31GContinue at https://claude.ai/code/session_01AbC-x_9\r\n".utf8)
        let text = ChatRemoteTransport.plainTerminal(raw)
        XCTAssertTrue(text.lowercased().contains("/remote-control is active"), text)
        XCTAssertEqual(ChatRemoteTransport.remoteURL(text)?.absoluteString, "https://claude.ai/code/session_01AbC-x_9")
        // Forward moves too, and a move next to a real space leaves one space.
        XCTAssertEqual(ChatRemoteTransport.plainTerminal(Data("a\u{1b}[3Cb \u{1b}[5Gc\u{1b}[1;31md".utf8)), "a b cd", "colour codes still vanish without a space")
    }
}
