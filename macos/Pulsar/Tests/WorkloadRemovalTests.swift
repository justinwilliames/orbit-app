import XCTest
@testable import Pulsar

@MainActor
final class WorkloadRemovalTests: XCTestCase {
    private func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
    private func node(_ id: String = "local_work", state: AgentNode.State = .idle,
                      activity: Double = 100, routine: String? = nil) -> AgentNode {
        AgentNode(id: id, title: "Work \"title\"", depth: 0, role: .program, region: nil,
                  state: state, detail: "Report", openPRs: 0, lastActivityAt: activity,
                  scheduledTaskId: routine, children: [])
    }
    private func snapshot(_ nodes: [AgentNode]) -> AgentMapSnapshot {
        AgentMapSnapshot(workloadNodes: nodes, tuckSessions: nodes.map {
            TuckAway.Session(id: $0.id, state: $0.state, routine: $0.scheduledTaskId, activity: $0.lastActivityAt)
        })
    }
    private func store(_ root: URL, delay: @escaping (Duration) async throws -> Void = { _ in
        try await Task.sleep(for: .seconds(60))
    }) -> AgentMapStore {
        AgentMapStore(clearedURL: root.appendingPathComponent("cleared.json"),
                      markDoneURL: root.appendingPathComponent("mark-done-queue.json"), removalDelay: delay, removalDeliver: { _ in .notAttempted })
    }
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("Timed out waiting for removal state")
    }
    private func activeCards(_ store: AgentMapStore) -> [WorkloadCardItem] {
        ProgramsBoard.columns(snapshot: store.snapshot, tucked: store.isTucked,
                              activeOnly: true, removed: store.isRemoved).flatMap { $0 }
    }
    private func tuckedCards(_ store: AgentMapStore) -> [WorkloadCardItem] {
        ProgramsBoard.columns(snapshot: store.snapshot, tucked: store.isTucked,
                              removed: store.isRemoved)[WorkloadColumn.allCases.firstIndex(of: .tucked)!]
    }

    func testRemoveIsImmediateLocalPersistentAndDoesNotUseComposer() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(root)
        store.apply(snapshot([node(state: .waiting)]))
        // A busy composer cannot block confirmed local Remove.
        try await ComposerCoordinator.shared.acquire()
        defer { ComposerCoordinator.shared.release() }
        store.remove("local_work")
        store.remove("local_work")
        XCTAssertTrue(activeCards(store).isEmpty)
        XCTAssertEqual(tuckedCards(store).map(\.node.id), ["local_work"])
        XCTAssertEqual(store.removalCount, 1)
        let record = try XCTUnwrap(TuckAway.load(from: root.appendingPathComponent("cleared.json"))["local_work"])
        XCTAssertEqual(record.rule, "removed")
        XCTAssertEqual(record.by, "user")
        XCTAssertEqual(record.activityAtClear, 100)
        XCTAssertTrue(record.tucked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("mark-done-queue.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("removed.json").path))
        let reloaded = self.store(root)
        reloaded.apply(snapshot([node(state: .waiting)]))
        XCTAssertTrue(activeCards(reloaded).isEmpty)
        store.bringBack("local_work")
    }

    func testLegacyRemovalsMigrateIntoExistingTuckStoreOnce() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("cleared.json")
        let existing = TuckAway.Record(clearedAt: 50, rule: "manual", by: "user", activityAtClear: 20, keep: false)
        try TuckAway.save(["local_tucked": existing, "local_work": existing], to: url)
        let legacy = root.appendingPathComponent("removed.json")
        try Data(#"{"local_work":{"removedAt":200,"activityAtRemove":100},"invalid":{"removedAt":200,"activityAtRemove":100}}"#.utf8).write(to: legacy)
        let migrated = try TuckAway.load(from: url)
        XCTAssertEqual(migrated["local_tucked"], existing)
        XCTAssertEqual(migrated["local_work"], TuckAway.Record(clearedAt: 200, rule: "removed", by: "user", activityAtClear: 100, keep: false))
        XCTAssertNil(migrated["invalid"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertEqual(try TuckAway.load(from: url), migrated)
        let store = store(root)
        store.apply(snapshot([node(routine: "routine")]))
        store.apply(snapshot([node("local_future", activity: 300, routine: "routine")]))
        XCTAssertTrue(store.isRemoved("local_future"))
    }

    func testNoRemoveOnContainersOrEitherConfiguredSeat() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/scope")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = root.appendingPathComponent(".claude/command-centre.json")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"chiefOfStaffSessionId":"seat","commandCentreSessionId":"cli_router"}"#.utf8).write(to: config)
        for id in ["local_parent", "local_previous", "local_root", "local_seat", "local_router", "local_work"] {
            var raw: [String: Any] = ["sessionId": id, "title": id, "lastActivityAt": 100]
            if id == "local_router" { raw["cliSessionId"] = "cli_router" }
            try JSONSerialization.data(withJSONObject: raw).write(to: directory.appendingPathComponent(id + ".json"))
        }
        let child: [String: Any] = ["sessionId": "local_child", "title": "Child", "isArchived": true,
            "lineageDetached": true, "spawnedFrom": ["sessionId": "local_parent"],
            "previousSpawnedFrom": ["sessionId": "local_previous"], "startChain": ["firstSessionId": "local_root"]]
        try JSONSerialization.data(withJSONObject: child).write(to: directory.appendingPathComponent("local_child.json"))
        let store = store(root)
        store.apply(AgentMapReader(home: root).build())
        for id in ["local_parent", "local_previous", "local_root", "local_seat", "local_router", "not_local", "local_unknown"] {
            XCTAssertFalse(store.canRemove(id), id)
            store.remove(id)
            XCTAssertFalse(store.isRemoved(id), id)
        }
        XCTAssertTrue(store.canRemove("local_work"))
        XCTAssertTrue(store.cleared.isEmpty)
    }

    func testQueueAppendsAtomicallyDeduplicatesAndNeverDeletesExistingEntries() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("nested/mark-done-queue.json")
        let first = MarkDoneQueue.Request(sessionId: "local_first", title: "First", requestedAt: 100)
        try MarkDoneQueue.append([first], to: url)
        // An open descriptor still reads the old complete array after replacement.
        let old = try FileHandle(forReadingFrom: url)
        defer { try? old.close() }
        let original = try Data(contentsOf: url)
        let second = MarkDoneQueue.Request(sessionId: "local_second", title: "Second", requestedAt: 200)
        try MarkDoneQueue.append([second, first, second], to: url)
        XCTAssertEqual(try old.readToEnd(), original)
        XCTAssertEqual(try JSONDecoder().decode([MarkDoneQueue.Request].self, from: Data(contentsOf: url)), [first, second])
        try MarkDoneQueue.append([.init(sessionId: first.sessionId, title: "Changed", requestedAt: 999)], to: url)
        XCTAssertEqual(try JSONDecoder().decode([MarkDoneQueue.Request].self, from: Data(contentsOf: url)), [first, second])
        // Preserve fields Pulsar does not own too.
        try Data(#"[{"sessionId":"foreign","title":"Existing","requestedAt":1,"extra":true}]"#.utf8).write(to: url)
        try MarkDoneQueue.append([second], to: url)
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0]["extra"] as? Bool, true)
        try Data("broken".utf8).write(to: url)
        XCTAssertThrowsError(try MarkDoneQueue.append([first], to: url))
        XCTAssertEqual(try Data(contentsOf: url), Data("broken".utf8))
        XCTAssertTrue(MarkDoneQueue.url.path.hasSuffix(".claude/command-centre/mark-done-queue.json"))
    }

    func testQueueConcurrentAppendsPreserveEverySession() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("mark-done-queue.json")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                group.addTask {
                    try MarkDoneQueue.append([.init(sessionId: "local_\(index)", title: "Work", requestedAt: 100)], to: url)
                }
            }
            try await group.waitForAll()
        }
        let saved = try JSONDecoder().decode([MarkDoneQueue.Request].self, from: Data(contentsOf: url))
        XCTAssertEqual(Set(saved.map(\.sessionId)), Set((0..<20).map { "local_\($0)" }))
    }

    func testFailedNormalSendQueuesOnlyAfterBatchWindow() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        var gate: CheckedContinuation<Void, Never>?
        let store = store(root) { duration in
            XCTAssertEqual(duration, .seconds(3))
            await withCheckedContinuation { gate = $0 }
        }
        store.apply(snapshot([node()]))
        store.remove("local_work")
        try await waitUntil { gate != nil }
        let url = root.appendingPathComponent("mark-done-queue.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        gate?.resume()
        try await waitUntil { (try? JSONDecoder().decode([MarkDoneQueue.Request].self, from: Data(contentsOf: url)))?.isEmpty == false }
        XCTAssertEqual(store.removalCount, 0)
        XCTAssertTrue(store.isRemoved("local_work"))
        let queued = try JSONDecoder().decode([MarkDoneQueue.Request].self, from: Data(contentsOf: url))
        XCTAssertEqual(queued.map(\.sessionId), ["local_work"])
        XCTAssertEqual(queued.first?.title, "Work \"title\"")
        XCTAssertGreaterThan(queued.first?.requestedAt ?? 0, 0)
        store.bringBack("local_work") // Recovery leaves the append-only fallback intact.
        store.apply(snapshot([node(activity: 101)]))
        XCTAssertFalse(store.isRemoved("local_work"))
        store.bringBack("local_work")
        XCTAssertEqual(try JSONDecoder().decode([MarkDoneQueue.Request].self, from: Data(contentsOf: url)), queued)
    }

    func testRoutineRemoveDismissesAllRunsAndFutureRunsUntilBroughtBack() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let nodes = [node("local_old", state: .waiting, routine: "routine"),
                     node("local_new", activity: 200, routine: "routine"),
                     node("local_archived", state: .archived, routine: "routine")]
        let store = store(root) { _ in }
        store.apply(snapshot(nodes))
        XCTAssertEqual(activeCards(store).count, 1)
        XCTAssertEqual(activeCards(store).first?.node.runCount, 2)
        XCTAssertEqual(activeCards(store).first?.allRequests.count, 1)
        store.remove("local_old")
        XCTAssertTrue(activeCards(store).isEmpty)
        for id in nodes.map(\.id) {
            XCTAssertEqual(store.cleared[id]?.scheduledTaskId, "routine")
            XCTAssertTrue(store.isRemoved(id))
        }
        try await waitUntil { store.removalCount == 0 }
        // Remove remains successful without any sidebar processing; scheduled runs never queue.
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("mark-done-queue.json").path))
        let reloaded = self.store(root)
        let future = node("local_future", state: .waiting, activity: 400, routine: "routine")
        reloaded.apply(snapshot(nodes + [future]))
        XCTAssertTrue(activeCards(reloaded).isEmpty)
        XCTAssertEqual(tuckedCards(reloaded).count, 1)
        XCTAssertEqual(tuckedCards(reloaded).first?.node.runCount, 4)
        reloaded.bringBack("local_future")
        XCTAssertFalse(reloaded.isRemoved("local_old"))
        XCTAssertFalse(reloaded.isRemoved("local_future"))
        XCTAssertEqual(activeCards(reloaded).first?.node.runCount, 3)
    }

    func testBringBackRestoresRemovedNormalSessionsAndEntireRoutineIncludingNewRun() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(root)
        let nodes = [node("local_first"), node("local_second"), node("local_old", routine: "routine")]
        store.apply(snapshot(nodes))
        for id in nodes.map(\.id) { store.remove(id) }
        XCTAssertTrue(activeCards(store).isEmpty)
        store.apply(snapshot(nodes + [node("local_future", routine: "routine")]))
        XCTAssertTrue(store.isRemoved("local_future"))
        XCTAssertEqual(tuckedCards(store).count, 3)
        store.bringBack("local_future")
        store.bringBack("local_first")
        store.bringBack("local_second")
        XCTAssertEqual(store.removalCount, 0)
        XCTAssertEqual(activeCards(store).count, 3)
        XCTAssertTrue(tuckedCards(store).isEmpty)
        XCTAssertTrue(try TuckAway.load(from: root.appendingPathComponent("cleared.json")).values.allSatisfy { !$0.tucked })
    }

    func testRemovedNormalSessionReturnsOnlyOnItsOwnNewActivityAndCancelsPendingQueue() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        var gate: CheckedContinuation<Void, Never>?
        let store = store(root) { _ in await withCheckedContinuation { gate = $0 } }
        store.apply(snapshot([node(), node("local_other")]))
        store.remove("local_work")
        try await waitUntil { gate != nil }
        store.apply(snapshot([node(state: .waiting, activity: 99), node("local_other", activity: 999)]))
        XCTAssertTrue(store.isRemoved("local_work"))
        store.apply(snapshot([node(state: .waiting), node("local_other", activity: 1000)]))
        XCTAssertTrue(store.isRemoved("local_work"))
        store.apply(snapshot([node(activity: 101), node("local_other", activity: 1000)]))
        XCTAssertFalse(store.isRemoved("local_work"))
        XCTAssertEqual(store.removalCount, 0)
        XCTAssertTrue(activeCards(store).contains { $0.node.id == "local_work" })
        gate?.resume()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("mark-done-queue.json").path))
        let reloaded = self.store(root)
        reloaded.apply(snapshot([node(activity: 101)]))
        XCTAssertFalse(reloaded.isRemoved("local_work"))
    }

    func testQueueFailureIsSilentAndDoesNotRollBackRemoval() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("mark-done-queue.json")
        try Data("malformed".utf8).write(to: url)
        let activity = ActionActivity(url: root.appendingPathComponent("activity.json"))
        let store = AgentMapStore(clearedURL: root.appendingPathComponent("cleared.json"), markDoneURL: url,
            removalDelay: { _ in }, removalDeliver: { _ in .notAttempted }, activity: activity)
        store.apply(snapshot([node()]))
        store.remove("local_work")
        try await waitUntil { activity.entries.last?.outcome == "Removed locally · couldn't save fallback" }
        XCTAssertTrue(store.isRemoved("local_work"))
        XCTAssertNil(store.tuckError)
        XCTAssertEqual(try Data(contentsOf: url), Data("malformed".utf8))
    }

    func testLocalPersistenceFailureDoesNotShowSuccessfulRemovalOrQueue() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(root)
        store.apply(snapshot([node()]))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("cleared.json"), withIntermediateDirectories: true)
        store.remove("local_work")
        XCTAssertNil(store.tuckError)
        let log = ActionActivity(url: root.appendingPathComponent("cleared.json.activity.json"))
        XCTAssertEqual(log.entries.last?.outcome, "Couldn't save removal")
        XCTAssertFalse(store.isRemoved("local_work"))
        XCTAssertEqual(store.removalCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("mark-done-queue.json").path))
    }

    func testLegacyJournalWithoutKindDecodesAsAcceptAndOldRemoveIsInert() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = AcceptJournal.Entry(id: "legacy", requestID: "proposal", actionHash: AcceptJournal.digest("action"),
            nonce: UUID().uuidString, destination: "https://claude.ai/code/session", payloadDigest: AcceptJournal.digest("message"), state: .confirmed)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
        raw.removeValue(forKey: "kind")
        let decoded = try JSONDecoder().decode(AcceptJournal.Entry.self, from: JSONSerialization.data(withJSONObject: raw))
        XCTAssertEqual(decoded.kind, .accept)
        XCTAssertEqual(decoded, entry)
        let journal = AcceptJournal(url: root.appendingPathComponent("journal.jsonl"))
        try journal.append(entry)
        raw["kind"] = "remove"
        raw["id"] = "old-remove"
        raw["requestID"] = "local_old"
        raw["state"] = "unknown"
        raw.removeValue(forKey: "transportVersion")
        var data = try JSONSerialization.data(withJSONObject: raw); data.append(10)
        let handle = try FileHandle(forWritingTo: journal.url)
        try handle.seekToEnd(); try handle.write(contentsOf: data); try handle.close()
        let sender = OrchestratorSender(journal: journal, deliver: { _, _ in XCTFail("Legacy Remove must never send"); return true })
        XCTAssertNil(sender.journalError)
        let saved = try journal.read()
        XCTAssertEqual(saved.first { $0.kind == .accept }, entry)
        XCTAssertTrue(try XCTUnwrap(saved.first { $0.kind == .remove }).dismissed)
        XCTAssertNil(sender.phases["local_old"])
        XCTAssertTrue(sender.activity.entries.contains { $0.kind == "Remove" })
    }

    func testNoToastOrUndoInViewTreeAndHistoryRemains() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/CommandCentre")
        for file in ["CommandCentreView.swift", "WorkloadBoard.swift", "ActionActivity.swift", "OrchestratorSender.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            for removed in ["ActionToast", "AcceptStatusBanner", "RemovalStatusBanner", "showToast", "Undo", "undoable"] {
                XCTAssertFalse(text.contains(removed), "\(removed) in \(file)")
            }
        }
        let view = try String(contentsOf: sources.appendingPathComponent("CommandCentreView.swift"), encoding: .utf8)
        // The header has one reload control and no Activity button (the owner asked for both).
        XCTAssertFalse(view.contains("ActivityLogButton"))
        XCTAssertTrue(view.contains("HeaderReloadButton("))
        XCTAssertTrue(view.contains("NSEvent.modifierFlags.contains(.option) { reloadBoth() }"))
        let board = try String(contentsOf: sources.appendingPathComponent("WorkloadBoard.swift"), encoding: .utf8)
        XCTAssertFalse(board.contains("phase.notice"))
        XCTAssertTrue(board.contains(".onKeyPress(.escape) { confirmation.cancel()"))
        XCTAssertTrue(board.contains("Button(\"Bring back\")"))
        let panel = try String(contentsOf: sources.appendingPathComponent("ChiefOfStaffPanel.swift"), encoding: .utf8)
        XCTAssertFalse(panel.contains("if let notice = model.pasteNotice"))
    }

}

extension WorkloadRemovalTests {
    func testConfirmedBatchSendsOneMessageForNormalSessionsOnly() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        var gates: [CheckedContinuation<Void, Never>] = []
        var batches: [[MarkDoneQueue.Request]] = []
        let activity = ActionActivity(url: root.appendingPathComponent("activity.json"))
        let store = AgentMapStore(clearedURL: root.appendingPathComponent("cleared.json"),
            markDoneURL: root.appendingPathComponent("queue.json"),
            removalDelay: { _ in await withCheckedContinuation { gates.append($0) } },
            removalDeliver: { requests in batches.append(requests); return .confirmed }, activity: activity)
        store.apply(snapshot([node("local_first"), node("local_second"), node("local_run", routine: "routine")]))
        for id in ["local_first", "local_second"] {
            store.remove(id)
            try await waitUntil { gates.count == store.removalCount }
        }
        store.remove("local_run")
        XCTAssertTrue(batches.isEmpty)
        for gate in gates { gate.resume() }
        try await waitUntil { activity.entries.last?.outcome == "Marked done request sent" }
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(batches[0].map(\.sessionId), ["local_first", "local_second"])
        let text = OrchestratorSender.removedText(batches[0], nonce: "batch")
        XCTAssertEqual(text.components(separatedBy: "\n").count, 2)
        XCTAssertTrue(text.contains("Remove: mark Work \"title\" (local_first) done in the sidebar. Don't archive or delete. (via: one-click remove) [pulsar:batch]"))
        XCTAssertFalse(text.contains("local_run"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("queue.json").path))
        XCTAssertEqual(store.removalCount, 0)
    }

    func testBothSendFailureOutcomesAppendFallbackOnceWithoutComposerNotice() async throws {
        for outcome in [OrchestratorSender.Delivery.notAttempted, .unknown] {
            let root = root()
            defer { try? FileManager.default.removeItem(at: root) }
            var sends = 0
            let activity = ActionActivity(url: root.appendingPathComponent("activity.json"))
            let url = root.appendingPathComponent("queue.json")
            let store = AgentMapStore(clearedURL: root.appendingPathComponent("cleared.json"), markDoneURL: url,
                removalDelay: { _ in }, removalDeliver: { _ in sends += 1; return outcome }, activity: activity)
            store.apply(snapshot([node()]))
            store.remove("local_work")
            try await waitUntil { activity.entries.last?.outcome == "Removed locally · queued for Orchestrator" }
            XCTAssertEqual(sends, 1)
            XCTAssertEqual(try JSONDecoder().decode([MarkDoneQueue.Request].self, from: Data(contentsOf: url)).map(\.sessionId), ["local_work"])
            XCTAssertTrue(store.isRemoved("local_work"))
            XCTAssertFalse(activity.entries.contains { $0.outcome.contains("composer") })
        }
    }

    func testActivityHistoryBoundAndRestore() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("activity.json")
        let activity = ActionActivity(url: url)
        for index in 0..<60 {
            activity.record(id: "\(index)", kind: ["Accept", "Remove", "Chat"][index % 3], title: "Title \(index)", outcome: "Outcome", retry: {})
        }
        XCTAssertEqual(activity.entries.count, 50)
        XCTAssertEqual(activity.entries.first?.id, "10")
        XCTAssertNil(activity.retry["0"])
        XCTAssertNotNil(activity.retry["59"])
        let restored = ActionActivity(url: url)
        XCTAssertEqual(restored.entries, activity.entries)
        XCTAssertEqual(restored.entries.last?.kind, "Chat")
    }

    func testConfirmationCancelAndEscapeHaveNoSideEffectsThenConfirmCommitsBeforeSend() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        var sends = 0
        let store = AgentMapStore(clearedURL: root.appendingPathComponent("cleared.json"),
            markDoneURL: root.appendingPathComponent("queue.json"), removalDelay: { _ in }, removalDeliver: { _ in
                let saved = try? TuckAway.load(from: root.appendingPathComponent("cleared.json"))
                XCTAssertEqual(saved?["local_work"]?.rule, "removed")
                sends += 1
                return .confirmed
            })
        let sender = OrchestratorSender(journal: AcceptJournal(url: root.appendingPathComponent("journal.jsonl")))
        store.apply(snapshot([node()]))
        let confirmation = store.confirmation
        confirmation.request(.remove("local_work"))
        XCTAssertEqual(confirmation.pending?.prompt, "Remove?")
        XCTAssertFalse(store.isRemoved("local_work"))
        XCTAssertTrue(confirmation.cancel()) // Same cancellation invoked by Esc and Cancel.
        confirmation.confirm(store: store, sender: sender)
        XCTAssertFalse(store.isRemoved("local_work"))
        XCTAssertFalse(confirmation.cancel())
        confirmation.request(.remove("local_work"))
        confirmation.confirm(store: store, sender: sender)
        XCTAssertNil(confirmation.pending)
        XCTAssertTrue(store.isRemoved("local_work"))
        XCTAssertEqual(sends, 0)
        confirmation.confirm(store: store, sender: sender)
        try await waitUntil { sends == 1 }
    }

    func testOldComposerFailuresAreDismissedOnLaunchAndRemainInLog() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = AcceptJournal(url: root.appendingPathComponent("journal.jsonl"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var data = Data()
        for state in ["unknown", "notSent"] {
            let entry = AcceptJournal.Entry(id: state, requestID: state, actionHash: AcceptJournal.digest(state),
                nonce: UUID().uuidString, destination: "https://claude.ai/code/session_fixture",
                payloadDigest: AcceptJournal.digest("payload"), title: "Old \(state)", state: .unknown)
            var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
            raw["state"] = state
            raw.removeValue(forKey: "transportVersion")
            data.append(try JSONSerialization.data(withJSONObject: raw)); data.append(10)
        }
        try data.write(to: journal.url)
        let sender = OrchestratorSender(journal: journal)
        XCTAssertNil(sender.journalError)
        XCTAssertTrue(try journal.read().allSatisfy(\.dismissed))
        XCTAssertEqual(sender.activity.entries.count, 2)
        XCTAssertFalse(sender.canAccept("unknown"))
    }
}

extension WorkloadRemovalTests {
    func testFailedFallbackRetrySurvivesRestartAndRemainsRetryableUntilSaved() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("activity.json")
        let queue = root.appendingPathComponent("queue.json")
        let activity = ActionActivity(url: log)
        try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
        let requests = [MarkDoneQueue.Request(sessionId: "local_fixture", title: "Fixture", requestedAt: 100)]
        activity.recordFallback(id: "remove", title: "Fixture", requests: requests, queue: queue, saved: false)
        let restored = ActionActivity(url: log)
        XCTAssertNotNil(restored.retry["remove"])
        restored.retry["remove"]?()
        try await waitUntil { restored.entries.last?.time != activity.entries.last?.time }
        XCTAssertNotNil(restored.retry["remove"])
        try FileManager.default.removeItem(at: queue)
        restored.retry["remove"]?()
        try await waitUntil { restored.entries.last?.outcome == "Removed locally · queued for Orchestrator" }
        XCTAssertNil(restored.retry["remove"])
        XCTAssertEqual(try JSONDecoder().decode([MarkDoneQueue.Request].self, from: Data(contentsOf: queue)), requests)
    }

    func testImportingOldJournalDoesNotEvictTheLatestFiftyActivities() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let activity = ActionActivity(url: root.appendingPathComponent("activity.json"))
        for index in 0..<50 { activity.record(id: "new-\(index)", kind: "Chat", title: "Title", outcome: "Ready") }
        let latest = activity.entries
        for index in 0..<60 {
            activity.restore(id: "old-\(index)", kind: "Accept", title: "Old proposal", outcome: "Dismissed", time: Date(timeIntervalSince1970: 0))
        }
        XCTAssertEqual(activity.entries, latest)
    }
}


extension WorkloadRemovalTests {
    func testScheduledRecordLinkageNeverSendsOrQueuesAndDismissesRoutine() async throws {
        for linkage: [String: Any] in [
            ["scheduledTaskId": "routine"],
            ["scheduledTaskId": "routine", "scheduledRunContinued": true],
            ["scheduledRunContinued": true],
            ["scheduledTaskId": "", "scheduledRunContinued": true]
        ] {
            let root = root()
            defer { try? FileManager.default.removeItem(at: root) }
            let directory = root.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/scope")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for id in ["local_old", "local_new"] {
                var raw = linkage
                raw["sessionId"] = id
                raw["title"] = "Ordinary title"
                raw["lastActivityAt"] = 100
                try JSONSerialization.data(withJSONObject: raw).write(to: directory.appendingPathComponent(id + ".json"))
            }
            let queue = root.appendingPathComponent("queue.json")
            var sends = 0
            var batchTimers = 0
            let store = AgentMapStore(clearedURL: root.appendingPathComponent("cleared.json"), markDoneURL: queue,
                removalDelay: { _ in batchTimers += 1 }, removalDeliver: { _ in sends += 1; return .notAttempted })
            store.apply(AgentMapReader(home: root).build())
            XCTAssertNotNil(store.snapshot.tuckSessions.first { $0.id == "local_old" }?.routine)
            store.confirmation.request(.remove("local_old"))
            let sender = OrchestratorSender(journal: AcceptJournal(url: root.appendingPathComponent("journal.jsonl")))
            store.confirmation.confirm(store: store, sender: sender)
            for _ in 0..<20 { await Task.yield() }
            XCTAssertTrue(store.isRemoved("local_old"))
            if linkage["scheduledTaskId"] as? String == "routine" {
                XCTAssertTrue(store.isRemoved("local_new"))
                XCTAssertTrue(activeCards(store).isEmpty)
            }
            XCTAssertEqual(sends, 0)
            XCTAssertEqual(batchTimers, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: queue.path))
        }
        XCTAssertNil(ScheduledRun.routine(in: ["sessionId": "local_normal", "title": "Scheduled task daily run"]))
    }

    func testRemovedPendingRequestIsInTuckedFilterAndBringBackRestoresIt() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(root)
        let pending = node(state: .waiting, activity: Date().timeIntervalSince1970 * 1000)
        store.apply(snapshot([pending]))
        XCTAssertFalse(store.snapshot.requests.isEmpty)
        store.remove(pending.id)
        XCTAssertTrue(activeCards(store).isEmpty)
        XCTAssertEqual(tuckedCards(store).map(\.node.id), [pending.id])
        store.bringBack(pending.id)
        XCTAssertEqual(activeCards(store).map(\.node.id), [pending.id])
        XCTAssertTrue(tuckedCards(store).isEmpty)
    }
}


extension WorkloadRemovalTests {
    func testAcceptedCardExitsAndANewerRequestCanSurfaceAgain() throws {
        let now = Date().timeIntervalSince1970 * 1000
        var session = node(activity: now - 1000)
        session.proposals = [Proposal(id: "accepted", title: "Proposal", createdAt: now - 1000, instruction: "Do it")]
        let acceptedID = session.id + ":proposal:accepted"
        let acceptedAt: (String) -> Double? = { $0 == acceptedID ? now : nil }
        XCTAssertEqual(ProgramsBoard.columns(snapshot: snapshot([session]), tucked: { _ in false }).flatMap { $0 }.count, 1)
        XCTAssertTrue(ProgramsBoard.columns(snapshot: snapshot([session]), tucked: { _ in false }, acceptedAt: acceptedAt).flatMap { $0 }.isEmpty)
        session.proposals.append(Proposal(id: "new", title: "New proposal", createdAt: now + 1, instruction: "New work"))
        let cards = ProgramsBoard.columns(snapshot: snapshot([session]), tucked: { _ in false }, acceptedAt: acceptedAt).flatMap { $0 }
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards.first?.allRequests.map(\.id), [session.id + ":proposal:new"])
    }
}
