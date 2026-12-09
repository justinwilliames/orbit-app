import XCTest
@testable import Pulsar

/// Replays stream-json into the chat; records every launch and every write. No CLI runs.
@MainActor
final class HistoryReplayTransport: ChatTransport {
    var starts: [[String]] = []
    var writes: [[String: Any]] = []
    var interrupted = false
    var continuation: AsyncStream<ChatTransportEvent>.Continuation?
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        starts.append(arguments)
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        self.continuation = continuation
        return stream
    }
    func write(_ data: Data) throws { writes.append(try JSONSerialization.jsonObject(with: data) as! [String: Any]) }
    func interrupt() throws { interrupted = true }
    func stop() { continuation?.finish(); continuation = nil }
}

@MainActor
final class ChatHistoryTests: XCTestCase {
    private func temporaryFolder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chat-history-\(name)-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    /// A store whose "Trash" is a second temporary folder, so no test touches the user's Trash.
    private func makeStore() throws -> (ChatConversationStore, URL) {
        let folder = try temporaryFolder("store"), trash = try temporaryFolder("trash")
        let store = ChatConversationStore(directory: folder.appendingPathComponent("Conversations")) { url in
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        }
        return (store, trash)
    }
    private func makeModel(store: ChatConversationStore) throws -> (NativeChatModel, HistoryReplayTransport) {
        let home = try temporaryFolder("home")
        let transport = HistoryReplayTransport()
        let model = NativeChatModel(transport: transport, cwd: home, accounts: ClaudeAccounts(home: home),
                                    permissions: PermissionCenter(home: home), conversations: store,
                                    resolve: { URL(fileURLWithPath: "/fixture/claude") })
        return (model, transport)
    }
    private func lines(_ objects: [[String: Any]]) throws -> Data {
        var data = Data()
        for object in objects { data.append(try JSONSerialization.data(withJSONObject: object)); data.append(0x0a) }
        return data
    }
    private func turn(_ model: NativeChatModel, _ prompt: String, reply: String, session: String, uuid: String) throws {
        model.draft = prompt; model.sendDraft()
        model.receive(try lines([
            ["type": "system", "subtype": "init", "session_id": session, "tools": []],
            ["type": "assistant", "uuid": uuid, "message": ["content": [["type": "text", "text": reply]]]],
            ["type": "result", "is_error": false, "session_id": session]]))
    }
    private func record(_ id: String, title: String, updated: Date, messages: [(ChatMessageRecord.Role, String)] = []) -> ChatConversationRecord {
        ChatConversationRecord(id: id, title: title, providerID: ClaudeCodeProvider.id, createdAt: updated, updatedAt: updated,
                               messages: messages.enumerated().map { ChatMessageRecord(id: "\(id)-m\($0.offset)", role: $0.element.0, text: $0.element.1, createdAt: updated) })
    }

    // MARK: Store

    func testRecordRoundTripsExactlyThroughAFreshStore() throws {
        let (store, _) = try makeStore()
        let date = Date(timeIntervalSince1970: 1_765_000_000.123)
        let original = ChatConversationRecord(
            id: "conv-1", title: "Plan the spring beds", providerID: "claude-code", model: "sonnet", createdAt: date, updatedAt: date.addingTimeInterval(60),
            messages: [
                ChatMessageRecord(id: "u1", role: .user, text: "Plan the spring beds", attachments: [ChatAttachmentStub(name: "img-1", mediaType: "image/png")], createdAt: date),
                ChatMessageRecord(id: "a1", role: .assistant, text: "**Peas** first.\n\n- Compost", createdAt: date.addingTimeInterval(2)),
                ChatMessageRecord(id: "t1", role: .tool, text: "Read · done", detail: "{\"file_path\":\"notes.md\"}", createdAt: date.addingTimeInterval(3)),
                ChatMessageRecord(id: "r1", role: .artifact, text: "Planner", url: URL(string: "https://example.com/plan"), createdAt: date.addingTimeInterval(4))],
            providerState: ["claude.session": "session-a", "other.key": "kept as is"], parentID: "conv-0")
        try store.save(original)
        let reread = ChatConversationStore(directory: store.directory)
        XCTAssertEqual(reread.load("conv-1"), original)
        XCTAssertEqual(reread.summaries.map(\.id), ["conv-1"])
        // Atomic writes leave only the record itself behind.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.directory.path), ["conv-1.json"])
    }

    func testStoreRejectsIDsThatAreNotPlainFileNamesAndSkipsUnreadableFiles() throws {
        let (store, _) = try makeStore()
        XCTAssertThrowsError(try store.save(record("../escape", title: "x", updated: Date())))
        XCTAssertThrowsError(try store.save(record("a/b", title: "x", updated: Date())))
        try store.save(record("good-1", title: "Good", updated: Date()))
        try Data("not json".utf8).write(to: store.directory.appendingPathComponent("broken.json"))
        store.reload()
        XCTAssertEqual(store.summaries.map(\.id), ["good-1"])
        XCTAssertEqual(store.problem, "1 saved conversation could not be read.")
    }

    func testMoveToTrashMovesTheFileAndNeverDeletesIt() throws {
        let (store, trash) = try makeStore()
        try store.save(record("keep-1", title: "Keep", updated: Date()))
        try store.save(record("bin-1", title: "Bin", updated: Date()))
        try store.moveToTrash("bin-1")
        XCTAssertEqual(store.summaries.map(\.id), ["keep-1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL("bin-1").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: trash.appendingPathComponent("bin-1.json").path), "The file is in the Trash, recoverable")
        // The production default is the Finder Trash; the store never hard-deletes.
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Chat/ChatConversationStore.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("trashItem(at:"))
        XCTAssertFalse(source.contains("removeItem("))
    }

    func testDefaultStoreUnderTestsIsATemporaryFolderNotTheRealHistory() {
        let store = ChatConversationStore.makeDefault()
        XCTAssertNotEqual(store.directory, ChatConversationStore.defaultDirectory())
        XCTAssertTrue(store.directory.path.hasPrefix(FileManager.default.temporaryDirectory.path))
        XCTAssertTrue(ChatConversationStore.defaultDirectory(home: URL(fileURLWithPath: "/Users/example")).path
            .hasSuffix("Library/Application Support/Pulsar/Chat/Conversations"))
    }

    // MARK: Title, groups, search, export

    func testTitleIsTheFirstUserLineTrimmedToAboutSixtyCharacters() {
        XCTAssertEqual(ChatHistory.title(from: "  Plan   the spring beds  \nsecond line"), "Plan the spring beds")
        XCTAssertEqual(ChatHistory.title(from: "\n\n   \nFirst real line"), "First real line")
        let long = ChatHistory.title(from: "Write a careful plan for the north bed, the south bed and the greenhouse, with watering zones")
        XCTAssertTrue(long.hasSuffix("…"))
        XCTAssertLessThanOrEqual(long.count, 61)
        XCTAssertEqual(long, "Write a careful plan for the north bed, the south bed and…")
        XCTAssertEqual(ChatHistory.title(from: "   "), ChatHistory.untitled)
        let messages = [ChatMessageRecord(id: "n", role: .notice, text: "Ready", createdAt: Date()),
                        ChatMessageRecord(id: "u", role: .user, text: "Second message wins", createdAt: Date())]
        XCTAssertEqual(ChatHistory.title(for: messages), "Second message wins")
        XCTAssertEqual(ChatHistory.title(for: [ChatMessageRecord(id: "u", role: .user, text: "", createdAt: Date())]), "Images")
        XCTAssertEqual(ChatHistory.title(for: []), ChatHistory.untitled)
    }

    func testGroupsAreTodayYesterdayLastSevenDaysOlderNewestFirst() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-10T09:00:00Z"))
        func at(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }
        let summaries = [
            ChatConversationStore.Summary(id: "old", title: "Old", updatedAt: at("2026-11-20T10:00:00Z"), messageCount: 2),
            ChatConversationStore.Summary(id: "early-today", title: "Early", updatedAt: at("2026-12-10T00:05:00Z"), messageCount: 2),
            ChatConversationStore.Summary(id: "yesterday-late", title: "Y", updatedAt: at("2026-12-09T23:59:00Z"), messageCount: 2),
            ChatConversationStore.Summary(id: "week", title: "W", updatedAt: at("2026-12-04T12:00:00Z"), messageCount: 2),
            ChatConversationStore.Summary(id: "late-today", title: "Late", updatedAt: at("2026-12-10T08:59:00Z"), messageCount: 2),
            ChatConversationStore.Summary(id: "eight-days", title: "E", updatedAt: at("2026-12-02T12:00:00Z"), messageCount: 2)]
        let groups = ChatHistory.groups(summaries, now: now, calendar: calendar)
        XCTAssertEqual(groups.map(\.bucket), [.today, .yesterday, .lastWeek, .older])
        XCTAssertEqual(groups.map { $0.items.map(\.id) }, [["late-today", "early-today"], ["yesterday-late"], ["week"], ["eight-days", "old"]])
        XCTAssertEqual(ChatHistory.groups([], now: now, calendar: calendar).count, 0)
    }

    func testSearchRanksTitleMatchesFirstNeedsEveryWordAndPointsAtTheMessage() {
        let now = Date()
        let records = [
            record("body-new", title: "Garden notes", updated: now, messages: [(.user, "What about watering?"), (.assistant, "Water the greenhouse daily in summer; early watering is best.")]),
            record("title", title: "Greenhouse watering plan", updated: now.addingTimeInterval(-86_400 * 3), messages: [(.user, "Greenhouse watering plan"), (.assistant, "Twice a week.")]),
            record("body-old", title: "Misc", updated: now.addingTimeInterval(-86_400 * 9), messages: [(.user, "The GREENHOUSE needs watering checks"), (.assistant, "Noted.")]),
            record("one-word", title: "Other", updated: now, messages: [(.user, "Greenhouse only"), (.assistant, "Fine.")]),
            record("accent", title: "Café list", updated: now, messages: [(.user, "Order for the cafe"), (.assistant, "Done.")])]
        let hits = ChatHistory.search("greenhouse watering", in: records)
        XCTAssertEqual(hits.map(\.conversationID), ["title", "body-new", "body-old"], "Title first, then newest; every word required")
        XCTAssertEqual(hits[1].messageID, "body-new-m1")
        XCTAssertTrue(hits[1].snippet.localizedCaseInsensitiveContains("greenhouse"))
        XCTAssertEqual(ChatHistory.search("cafe", in: records).map(\.conversationID), ["accent"], "Accent-insensitive")
        XCTAssertTrue(ChatHistory.search("   ", in: records).isEmpty)
        let long = String(repeating: "filler words here ", count: 20) + "the needle sits here " + String(repeating: "more text after ", count: 20)
        let snippet = ChatHistory.snippet(in: long, around: ["needle"])
        XCTAssertTrue(snippet.hasPrefix("…") && snippet.hasSuffix("…") && snippet.contains("needle"))
        XCTAssertLessThanOrEqual(snippet.count, 92)
    }

    func testMarkdownExportNamesEachSpeakerAndKeepsLinks() {
        let date = Date(timeIntervalSince1970: 1_765_000_000)
        var conversation = record("exp", title: "Spring beds", updated: date, messages: [(.user, "Plan the beds"), (.assistant, "**Peas** first."), (.tool, "Read · done")])
        conversation.messages.append(ChatMessageRecord(id: "art", role: .artifact, text: "Planner", url: URL(string: "https://example.com/p"), createdAt: date))
        let markdown = ChatHistory.markdown(conversation, assistantName: "Claude", exported: date)
        XCTAssertTrue(markdown.hasPrefix("# Spring beds\n"))
        XCTAssertTrue(markdown.contains("## You\n\nPlan the beds"))
        XCTAssertTrue(markdown.contains("## Claude\n\n**Peas** first."))
        XCTAssertTrue(markdown.contains("> Tool: Read · done"))
        XCTAssertTrue(markdown.contains("- Artifact: [Planner](https://example.com/p)"))
        XCTAssertEqual(ChatHistory.exportFileName(for: "Spring/beds: plan?"), "Spring beds plan.md")
        XCTAssertEqual(ChatHistory.exportFileName(for: "///"), "Conversation.md")
    }

    // MARK: The chat model

    func testACompletedTurnSavesTheRecordWithSessionAndTitleButNotPerToken() throws {
        let (store, _) = try makeStore()
        let (model, _) = try makeModel(store: store)
        model.draft = "Plan the spring beds\nwith detail"; model.sendDraft()
        model.receive(try lines([
            ["type": "system", "subtype": "init", "session_id": "session-a", "tools": []],
            ["type": "stream_event", "event": ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Peas "]]]]))
        XCTAssertNil(model.conversationID, "Nothing is saved while the reply streams")
        XCTAssertTrue(store.summaries.isEmpty)
        model.receive(try lines([["type": "stream_event", "event": ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "first."]]],
                                 ["type": "result", "is_error": false, "session_id": "session-a"]]))
        let id = try XCTUnwrap(model.conversationID)
        let saved = try XCTUnwrap(ChatConversationStore(directory: store.directory).load(id))
        XCTAssertEqual(saved.title, "Plan the spring beds")
        XCTAssertEqual(saved.providerID, "claude-code")
        XCTAssertEqual(saved.providerState["claude.session"], "session-a")
        XCTAssertEqual(saved.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(saved.messages.last?.text, "Peas first.")
        // A second turn updates the same file and keeps the first message's time and the title.
        let firstTime = saved.messages[0].createdAt
        store.reload()
        try store.rename(id, to: "Renamed by me")
        try turn(model, "And watering?", reply: "Twice a week.", session: "session-a", uuid: "a-2")
        let updated = try XCTUnwrap(ChatConversationStore(directory: store.directory).load(id))
        XCTAssertEqual(updated.messages.count, 4)
        XCTAssertEqual(updated.messages[0].createdAt, firstTime)
        XCTAssertEqual(updated.title, "Renamed by me", "A rename survives later saves")
        XCTAssertEqual(store.summaries.count, 1)
    }

    func testOpeningASavedConversationRestoresItAndTheNextSendResumesItsSession() throws {
        let (store, _) = try makeStore()
        let date = Date().addingTimeInterval(-3_600)
        var saved = record("old-1", title: "Spring beds", updated: date, messages: [(.user, "Plan the beds"), (.assistant, "Peas first.")])
        saved.providerState = ClaudeResumeState(session: "session-old", account: ClaudeAccount.default.name, lastAssistant: "a-old", anchors: [:]).encoded
        try store.save(saved)
        let (model, transport) = try makeModel(store: store)
        XCTAssertTrue(model.openConversation("old-1", scrollTo: "old-1-m1"))
        XCTAssertEqual(model.entries.map(\.text), ["Plan the beds", "Peas first."])
        XCTAssertEqual(model.conversationID, "old-1")
        XCTAssertEqual(model.sessionID, "session-old")
        XCTAssertEqual(model.scrollRequest?.entryID, "old-1-m1")
        XCTAssertFalse(model.historyVisible)
        model.draft = "And watering?"; model.sendDraft()
        let args = try XCTUnwrap(transport.starts.last)
        XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--resume")) + 1], "session-old")
        XCTAssertFalse(args.contains("--session-id"))
        XCTAssertFalse(args.contains("--fork-session"))
        model.receive(try lines([["type": "assistant", "uuid": "a-new", "message": ["content": [["type": "text", "text": "Twice a week."]]]],
                                 ["type": "result", "is_error": false, "session_id": "session-old"]]))
        XCTAssertEqual(store.load("old-1")?.messages.count, 4, "The reopened conversation keeps saving to its own file")
        XCTAssertEqual(store.summaries.count, 1)
    }

    func testAConversationFromAnotherAccountOpensButStartsANewSession() throws {
        let (store, _) = try makeStore()
        var saved = record("other-1", title: "Other account", updated: Date(), messages: [(.user, "Hi"), (.assistant, "Hello")])
        saved.providerState = ClaudeResumeState(session: "session-x", account: "some-other-account", lastAssistant: nil, anchors: [:]).encoded
        try store.save(saved)
        let (model, transport) = try makeModel(store: store)
        XCTAssertTrue(model.openConversation("other-1"))
        XCTAssertNil(model.sessionID)
        XCTAssertTrue(model.status.contains("another account"))
        model.draft = "Next"; model.sendDraft()
        XCTAssertFalse(try XCTUnwrap(transport.starts.last).contains("--resume"))
    }

    func testEditAndResendForksTheSessionAtTheEarlierReplyAndSavesABranchThatNamesItsParent() throws {
        let (store, _) = try makeStore()
        let (model, transport) = try makeModel(store: store)
        try turn(model, "Plan the beds", reply: "Peas first.", session: "session-a", uuid: "a-1")
        try turn(model, "And watering?", reply: "Twice a week.", session: "session-a", uuid: "a-2")
        let parent = try XCTUnwrap(model.conversationID)
        let second = try XCTUnwrap(model.entries.last { $0.kind == .user })
        XCTAssertTrue(model.editAndResend(entryID: second.id, text: "And feeding?"))
        XCTAssertEqual(model.entries.filter { $0.kind != .artifact }.map(\.text), ["Plan the beds", "Peas first.", "And feeding?"])
        XCTAssertNotEqual(model.conversationID, parent)
        XCTAssertEqual(model.parentConversationID, parent)
        let args = try XCTUnwrap(transport.starts.last)
        XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--resume")) + 1], "session-a")
        XCTAssertTrue(args.contains("--fork-session"))
        XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--resume-session-at")) + 1], "a-1")
        model.receive(try lines([
            ["type": "system", "subtype": "init", "session_id": "session-b", "tools": []],
            ["type": "assistant", "uuid": "b-1", "message": ["content": [["type": "text", "text": "Feed monthly."]]]],
            ["type": "result", "is_error": false, "session_id": "session-b"]]))
        XCTAssertFalse(model.launchOptions.forkSession, "Once forked, a restart resumes the branch itself")
        let branch = try XCTUnwrap(store.load(try XCTUnwrap(model.conversationID)))
        XCTAssertEqual(branch.parentID, parent)
        XCTAssertEqual(branch.providerState["claude.session"], "session-b")
        XCTAssertEqual(branch.messages.map(\.text), ["Plan the beds", "Peas first.", "And feeding?", "Feed monthly."])
        XCTAssertEqual(store.load(parent)?.messages.map(\.text), ["Plan the beds", "Peas first.", "And watering?", "Twice a week."], "The parent is untouched")
        // A later restart of the branch resumes session-b without forking again.
        model.disconnect()
        model.draft = "More"; model.sendDraft()
        let restart = try XCTUnwrap(transport.starts.last)
        XCTAssertEqual(restart[try XCTUnwrap(restart.firstIndex(of: "--resume")) + 1], "session-b")
        XCTAssertFalse(restart.contains("--fork-session"))
        XCTAssertFalse(restart.contains("--resume-session-at"))
    }

    /// The Edit action on a sent message, then Send, branches the conversation instead of appending.
    func testEditActionThenSendBranchesAtThatMessage() throws {
        let (store, _) = try makeStore()
        let (model, transport) = try makeModel(store: store)
        try turn(model, "Plan the beds", reply: "Peas first.", session: "session-a", uuid: "a-1")
        try turn(model, "And watering?", reply: "Twice a week.", session: "session-a", uuid: "a-2")
        let parent = try XCTUnwrap(model.conversationID)
        let second = try XCTUnwrap(model.entries.last { $0.kind == .user })
        model.edit(second.id)
        XCTAssertEqual(model.draft, "And watering?")
        XCTAssertEqual(model.editingEntryID, second.id)
        model.draft = "And feeding?"; model.sendDraft()
        XCTAssertNil(model.editingEntryID)
        XCTAssertEqual(model.entries.filter { $0.kind != .artifact }.map(\.text), ["Plan the beds", "Peas first.", "And feeding?"])
        XCTAssertEqual(model.parentConversationID, parent)
        let args = try XCTUnwrap(transport.starts.last)
        XCTAssertTrue(args.contains("--fork-session"))
        XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--resume-session-at")) + 1], "a-1")
    }

    func testEditingTheFirstMessageStartsFreshAndAnUnanchoredMessageIsRefused() throws {
        let (store, _) = try makeStore()
        let (model, transport) = try makeModel(store: store)
        try turn(model, "Plan the beds", reply: "Peas first.", session: "session-a", uuid: "a-1")
        let first = try XCTUnwrap(model.entries.first { $0.kind == .user })
        XCTAssertTrue(model.editAndResend(entryID: first.id, text: "Plan the pots"))
        XCTAssertEqual(model.entries.map(\.text), ["Plan the pots"])
        let args = try XCTUnwrap(transport.starts.last)
        XCTAssertTrue(args.contains("--session-id"))
        XCTAssertFalse(args.contains("--resume"))

        // A second message sent before the CLI reported any message id has no fork point.
        let (other, _) = try makeModel(store: store)
        other.draft = "One"; other.sendDraft()
        other.receive(try lines([["type": "assistant", "message": ["content": [["type": "text", "text": "No id here."]]]],
                                 ["type": "result", "is_error": false, "session_id": "session-c"]]))
        other.draft = "Two"; other.sendDraft()
        other.receive(try lines([["type": "result", "is_error": false, "session_id": "session-c"]]))
        let two = try XCTUnwrap(other.entries.last { $0.kind == .user })
        XCTAssertFalse(other.editAndResend(entryID: two.id, text: "Changed"))
        XCTAssertTrue(other.status.contains("can’t be edited"))
        XCTAssertFalse(other.editAndResend(entryID: two.id, text: "   "))
    }

    func testTrashingTheOpenConversationStartsANewOne() throws {
        let (store, trash) = try makeStore()
        let (model, _) = try makeModel(store: store)
        try turn(model, "Plan the beds", reply: "Peas first.", session: "session-a", uuid: "a-1")
        let id = try XCTUnwrap(model.conversationID)
        model.trashConversation(id)
        XCTAssertNil(model.conversationID)
        XCTAssertTrue(model.entries.isEmpty)
        XCTAssertTrue(store.summaries.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: trash.appendingPathComponent(id + ".json").path))
    }

    // MARK: Long threads

    func testLongThreadTimings() throws {
        let (store, _) = try makeStore()
        let (model, _) = try makeModel(store: store)
        let clock = ContinuousClock()
        // 500 entries through the real path: 250 sends, each answered and completed (each completion saves).
        let appended = clock.measure {
            for index in 0..<250 {
                try? turn(model, "Question \(index) about the garden plan", reply: "Answer \(index): " + String(repeating: "water the beds and check the soil. ", count: 6),
                          session: "session-long", uuid: "long-\(index)")
            }
        }
        XCTAssertEqual(model.entries.count, 500)
        let id = try XCTUnwrap(model.conversationID)
        let saved = try XCTUnwrap(store.load(id))
        XCTAssertEqual(saved.messages.count, 500)
        var save: Duration = .zero, load: Duration = .zero, open: Duration = .zero, search: Duration = .zero
        save = clock.measure { try? store.save(saved) }
        var reread: ChatConversationRecord?
        load = clock.measure { reread = ChatConversationStore(directory: store.directory).load(id) }
        XCTAssertEqual(reread?.messages.count, 500)
        let (fresh, _) = try makeModel(store: ChatConversationStore(directory: store.directory))
        open = clock.measure { _ = fresh.openConversation(id) }
        XCTAssertEqual(fresh.entries.count, 500)
        var hits: [ChatHistory.Hit] = []
        search = clock.measure { hits = store.search("Answer 249") }
        XCTAssertEqual(hits.first?.conversationID, id)
        func ms(_ d: Duration) -> String { String(format: "%.1f ms", Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000) }
        print("CHAT-LONG-THREAD append 500 entries (250 turns, saving after each)=\(ms(appended)) save 500-message record=\(ms(save)) load=\(ms(load)) open into model=\(ms(open)) search=\(ms(search))")
        // Generous ceilings so a busy machine does not flake; the printed numbers are the measurement.
        XCTAssertLessThan(load, .seconds(2))
        XCTAssertLessThan(open, .seconds(2))
    }
}
