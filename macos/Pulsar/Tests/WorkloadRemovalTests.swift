import XCTest
@testable import Pulsar

@MainActor
final class WorkloadRemovalTests: XCTestCase {
    private func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
    private func node(_ id: String = "local_work", state: AgentNode.State = .idle, activity: Double = 100) -> AgentNode {
        AgentNode(id: id, title: "Work \"title\"", depth: 0, role: .program, region: nil,
                  state: state, detail: "Report", openPRs: 0, lastActivityAt: activity, children: [])
    }
    private func snapshot(_ nodes: [AgentNode]) -> AgentMapSnapshot {
        AgentMapSnapshot(workloadNodes: nodes, tuckSessions: nodes.map {
            TuckAway.Session(id: $0.id, state: $0.state, activity: $0.lastActivityAt)
        })
    }
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("Timed out waiting for removal state")
    }
    private func cards(_ store: AgentMapStore) -> [WorkloadCardItem] {
        ProgramsBoard.columns(snapshot: store.snapshot, tucked: store.isTucked, removed: store.isRemoved).flatMap { $0 }
    }
    private func expectedText(_ context: SessionContext, nonce: String) -> String {
        "[Pulsar session]\nLocal id: \(context.id)\nTitle: \(context.title)\n[/Pulsar session]\n\nPlease mark this session as done in the sidebar (mark_completed on \(context.id)). Don't archive or delete it.\n(via: one-click remove) [pulsar:\(nonce)]"
    }

    func testPersistenceUsesLocalIDsAndRequiredFields() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("removed.json")
        let record = WorkloadRemoval.Record(removedAt: 200, activityAtRemove: 100)
        try WorkloadRemoval.save(["local_work": record, "invalid": record], to: url)
        XCTAssertEqual(try WorkloadRemoval.load(from: url), ["local_work": record])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: Double]])
        XCTAssertEqual(json, ["local_work": ["removedAt": 200, "activityAtRemove": 100]])
        XCTAssertTrue(WorkloadRemoval.url.path.hasSuffix("Library/Application Support/Pulsar/removed.json"))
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
        let journal = AcceptJournal(url: root.appendingPathComponent("journal.jsonl"))
        let sender = OrchestratorSender(journal: journal, deliver: { _, _ in XCTFail("Excluded session sent"); return true })
        let store = AgentMapStore(removedURL: root.appendingPathComponent("removed.json"), removalSender: sender)
        store.apply(AgentMapReader(home: root).build())
        for id in ["local_parent", "local_previous", "local_root", "local_seat", "local_router", "not_local", "local_unknown"] {
            XCTAssertFalse(store.canRemove(id), id)
            store.remove(id)
            XCTAssertFalse(store.isRemoved(id), id)
        }
        XCTAssertTrue(store.canRemove("local_work"))
        XCTAssertEqual(try journal.read(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("removed.json").path))
    }

    func testUndoRestoresImmediatelyAndSendsNothing() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = AcceptJournal(url: root.appendingPathComponent("journal.jsonl"))
        let removedURL = root.appendingPathComponent("removed.json")
        var gate: CheckedContinuation<Void, Never>?
        var calls = 0
        let sender = OrchestratorSender(journal: journal, delay: { duration in
            XCTAssertEqual(duration, .seconds(5))
            await withCheckedContinuation { gate = $0 }
        }, deliver: { _, _ in calls += 1; return true })
        let store = AgentMapStore(removedURL: removedURL, removalSender: sender)
        store.apply(snapshot([node()]))
        store.remove("local_work")
        XCTAssertTrue(cards(store).isEmpty)
        XCTAssertEqual(try WorkloadRemoval.load(from: removedURL)["local_work"]?.activityAtRemove, 100)
        let queued = try XCTUnwrap(journal.read().first)
        XCTAssertEqual(queued.kind, .remove)
        XCTAssertEqual(sender.phases[queued.requestID], .undoable)
        try await waitUntil { gate != nil }
        store.undoRemove(queued.requestID)
        XCTAssertEqual(cards(store).map(\.node.id), ["local_work"])
        XCTAssertEqual(try WorkloadRemoval.load(from: removedURL), [:])
        gate?.resume()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(try journal.read().map(\.state), [.cancelled])
    }

    func testOneSendPerClickExactMessageKindAndReturnOnNewActivity() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = AcceptJournal(url: root.appendingPathComponent("journal.jsonl"))
        let removedURL = root.appendingPathComponent("removed.json")
        var calls = 0
        var nonces = Set<String>()
        let sender = OrchestratorSender(journal: journal, delay: { _ in }, deliver: { context, nonce in
            calls += 1
            XCTAssertTrue(nonces.insert(nonce).inserted)
            let entry = try! XCTUnwrap(journal.read().first { $0.nonce == nonce })
            XCTAssertEqual(entry.state, .dispatched)
            XCTAssertEqual(entry.kind, .remove)
            XCTAssertEqual(OrchestratorSender.removedText(context, nonce: nonce), self.expectedText(context, nonce: nonce))
            XCTAssertEqual(entry.payloadDigest, AcceptJournal.digest(self.expectedText(context, nonce: nonce)))
            return true
        })
        let store = AgentMapStore(removedURL: removedURL, removalSender: sender)
        store.apply(snapshot([node()]))
        store.remove("local_work")
        store.remove("local_work")
        try await waitUntil { sender.accepted.count == 1 }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(try journal.read().count, 1)
        let reloaded = AgentMapStore(removedURL: removedURL, removalSender: sender)
        reloaded.apply(snapshot([node(activity: 99)]))
        XCTAssertTrue(cards(reloaded).isEmpty)
        reloaded.apply(snapshot([node(activity: 100)]))
        XCTAssertTrue(cards(reloaded).isEmpty)
        reloaded.apply(snapshot([node(activity: 101)]))
        XCTAssertEqual(cards(reloaded).map(\.node.id), ["local_work"])
        XCTAssertEqual(try WorkloadRemoval.load(from: removedURL), [:])
        reloaded.remove("local_work")
        try await waitUntil { sender.accepted.count == 2 }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(try journal.read().map(\.kind), [.remove, .remove])
    }

    func testRemovedCardsAreExcludedFromEveryColumnBeforeRequestAndRoutineGrouping() {
        let now = Date().timeIntervalSince1970 * 1000
        let nodes = [node("local_wait", state: .waiting, activity: now), node("local_move", state: .running, activity: now),
            node("local_stall", state: .stalled, activity: now), node("local_idle", activity: now),
            node("local_done", state: .done, activity: now), node("local_quiet", activity: 0), node("local_tuck", activity: now)]
        let snap = snapshot(nodes)
        let tucked: (String) -> Bool = { $0 == "local_tuck" }
        let original = ProgramsBoard.columns(snapshot: snap, tucked: tucked)
        XCTAssertTrue(original.allSatisfy { $0.count == 1 })
        for activeOnly in [false, true] {
            XCTAssertTrue(ProgramsBoard.columns(snapshot: snap, tucked: tucked, activeOnly: activeOnly, removed: { _ in true }).allSatisfy(\.isEmpty))
        }
        var older = node("local_older", activity: now - 1)
        older.scheduledTaskId = "routine"
        var newer = node("local_newer", activity: now)
        newer.scheduledTaskId = "routine"
        let unfolded = ProgramsBoard.columns(snapshot: snapshot([older, newer]), tucked: { _ in false }, removed: { $0 == newer.id }).flatMap { $0 }
        XCTAssertEqual(unfolded.map(\.node.id), [older.id])
    }

    func testNewActivityDuringUndoCancelsStaleDoneRequest() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = AcceptJournal(url: root.appendingPathComponent("journal.jsonl"))
        var gate: CheckedContinuation<Void, Never>?
        let sender = OrchestratorSender(journal: journal, delay: { _ in await withCheckedContinuation { gate = $0 } }, deliver: { _, _ in
            XCTFail("Newly active session must not be marked done during Undo"); return true
        })
        let store = AgentMapStore(removedURL: root.appendingPathComponent("removed.json"), removalSender: sender)
        store.apply(snapshot([node()]))
        store.remove("local_work")
        try await waitUntil { gate != nil }
        store.apply(snapshot([node(activity: 101)]))
        XCTAssertFalse(store.isRemoved("local_work"))
        XCTAssertEqual(try journal.read().map(\.state), [.cancelled])
        gate?.resume()
        for _ in 0..<20 { await Task.yield() }
    }

    func testUndoWindowEndsAfterFiveSecondsEvenWhenComposerIsBusy() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = AcceptJournal(url: root.appendingPathComponent("journal.jsonl"))
        var gate: CheckedContinuation<Void, Never>?
        var calls = 0
        let sender = OrchestratorSender(journal: journal, delay: { duration in
            XCTAssertEqual(duration, .seconds(5))
            await withCheckedContinuation { gate = $0 }
        }, deliver: { _, _ in calls += 1; return true })
        let store = AgentMapStore(removedURL: root.appendingPathComponent("removed.json"), removalSender: sender)
        store.apply(snapshot([node()]))
        try await ComposerCoordinator.shared.acquire()
        store.remove("local_work")
        let requestID = try XCTUnwrap(journal.read().first?.requestID)
        try await waitUntil { gate != nil }
        XCTAssertEqual(sender.phases[requestID], .undoable)
        gate?.resume()
        try await waitUntil { sender.phases[requestID] == .sending }
        store.undoRemove(requestID)
        XCTAssertTrue(store.isRemoved("local_work"))
        XCTAssertEqual(calls, 0)
        ComposerCoordinator.shared.release()
        try await waitUntil { sender.phases[requestID] == .sent }
        XCTAssertEqual(calls, 1)
    }

    func testGlobalUndoRestoresEveryQueuedRemoval() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = AcceptJournal(url: root.appendingPathComponent("journal.jsonl"))
        var gates: [CheckedContinuation<Void, Never>] = []
        let sender = OrchestratorSender(journal: journal, delay: { _ in await withCheckedContinuation { gates.append($0) } }, deliver: { _, _ in
            XCTFail("Global Undo must cancel every queued removal"); return true
        })
        let store = AgentMapStore(removedURL: root.appendingPathComponent("removed.json"), removalSender: sender)
        store.apply(snapshot([node("local_first"), node("local_second")]))
        store.remove("local_first")
        store.remove("local_second")
        try await waitUntil { gates.count == 2 }
        store.undoQueuedActions()
        XCTAssertEqual(Set(cards(store).map(\.node.id)), ["local_first", "local_second"])
        XCTAssertEqual(try journal.read().map(\.state), [.cancelled, .cancelled])
        for gate in gates { gate.resume() }
        for _ in 0..<20 { await Task.yield() }
    }

    func testLocalPersistenceFailurePreventsSend() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = AcceptJournal(url: root.appendingPathComponent("journal.jsonl"))
        let sender = OrchestratorSender(journal: journal, delay: { _ in }, deliver: { _, _ in XCTFail("Removal wasn't saved"); return true })
        let removedURL = root.appendingPathComponent("removed.json")
        let store = AgentMapStore(removedURL: removedURL, removalSender: sender)
        store.apply(snapshot([node()]))
        try FileManager.default.createDirectory(at: removedURL, withIntermediateDirectories: true)
        store.remove("local_work")
        XCTAssertNotNil(store.removalError)
        XCTAssertFalse(store.isRemoved("local_work"))
        XCTAssertEqual(try journal.read(), [])
    }

    func testLegacyJournalWithoutKindDecodesAsAccept() throws {
        let entry = AcceptJournal.Entry(id: "legacy", requestID: "proposal", actionHash: AcceptJournal.digest("action"),
            nonce: UUID().uuidString, destination: "https://claude.ai/code/session", payloadDigest: AcceptJournal.digest("message"), state: .confirmed)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
        raw.removeValue(forKey: "kind")
        let decoded = try JSONDecoder().decode(AcceptJournal.Entry.self, from: JSONSerialization.data(withJSONObject: raw))
        XCTAssertEqual(decoded.kind, .accept)
        XCTAssertEqual(decoded, entry)
    }

    func testUnknownSendIsNeverAutomaticallyRetriedOnRefreshOrRestart() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = AcceptJournal(url: root.appendingPathComponent("journal.jsonl"))
        var calls = 0
        let sender = OrchestratorSender(journal: journal, delay: { _ in }, deliver: { _, _ in calls += 1; return false })
        let store = AgentMapStore(removedURL: root.appendingPathComponent("removed.json"), removalSender: sender)
        store.apply(snapshot([node()]))
        store.remove("local_work")
        try await waitUntil { sender.phases.values.contains(.unconfirmed) }
        let restarted = OrchestratorSender(journal: journal, delay: { _ in }, deliver: { _, _ in calls += 1; return true })
        let reloaded = AgentMapStore(removedURL: root.appendingPathComponent("removed.json"), removalSender: restarted)
        reloaded.apply(snapshot([node()]))
        reloaded.remove("local_work")
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(try journal.read().map(\.state), [.unknown])
        XCTAssertEqual(try journal.read().map(\.kind), [.remove])
    }
}
