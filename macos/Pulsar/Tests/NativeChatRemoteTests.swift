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
        assert sys.argv[sys.argv.index('--remote-control')+1]=='Pulsar Orchestrator'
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
        XCTAssertEqual(ChatToolActivity.describe(name: "mcp__claude-artifacts__publish_version", input: [:]), "Using publish version")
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
        let args = ChatWire.permissionArguments(session: "s", cwd: cwd, home: root, bundled: bundle)
        XCTAssertEqual(Array(args.prefix(3)), ["--permission-prompt-tool", "mcp__pulsar_permissions__approve", "--mcp-config"])
        XCTAssertTrue(args[3].contains(helper.path.replacingOccurrences(of: "/", with: "\\/")) || args[3].contains(helper.path), args[3])
        // An installed helper still wins.
        let installed = root.appendingPathComponent(".claude/skills/pulsar/scripts/pulsar-permissions")
        try FileManager.default.createDirectory(at: installed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: installed)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: installed.path)
        XCTAssertEqual(ChatWire.permissionArguments(session: "s", cwd: cwd, home: root, bundled: bundle),
                       PermissionBridge.arguments(session: "s", name: "Orchestrator", cwd: cwd, home: root))
        let diagnostics = ChatDiagnostics()
        diagnostics.append(Data(("Error: MCP tool mcp__pulsar_permissions__approve (passed via --permission-prompt-tool) not found. Available MCP tools: " + String(repeating: "mcp__x__tool, ", count: 600) + "\n").utf8))
        XCTAssertTrue(try XCTUnwrap(diagnostics.reason).hasPrefix("Error: MCP tool mcp__pulsar_permissions__approve"))
        XCTAssertEqual(NativeChatModel.exitReason("Error: MCP tool mcp__pulsar_permissions__approve (passed via --permission-prompt-tool) not found. Available MCP tools: a, b"),
                       "Claude couldn’t reach Pulsar’s permission helper. Open Settings and run Set up Claude Code.")
    }
}
