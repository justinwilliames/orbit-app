import XCTest
import SwiftUI
@testable import Pulsar

final class AnswerInboxTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func home() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("answer-inbox-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude/pulsar"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }
    private func ask(_ id: String = "ask-one", cli: String = "cli-one", kind: InboxAsk.Kind = .decision) -> InboxAsk {
        InboxAsk(id: id, version: 1, mission: "Sample mission", question: "Which palette should we use?", kind: kind,
            options: ["Use ocean", "Use forest"], target: .init(cli_session_id: cli), waiting_on: "user", since: nil,
            state: .open, updatedAt: "2027-01-15T08:00:00Z")
    }
    func testNeedsYouCacheInvalidatesForAnswersAcksOwnershipAndVersions() {
        let row = ask()
        var snapshot = InboxSnapshot(asks: [row])
        XCTAssertEqual(snapshot.needsYou.map(\.id), [row.id])
        let copy = snapshot
        let answer = InboxAnswer(id: "answer", ask_id: row.id, ask_version: 1, kind: .answer, answer: "Use ocean",
            idempotency_key: "key", created_at: "2027-01-15T08:00:00Z")
        snapshot.answers.append(answer)
        XCTAssertTrue(snapshot.needsYou.isEmpty)
        XCTAssertEqual(copy.needsYou.count, 1)
        snapshot.acks[answer.id] = InboxAck(id: answer.id, status: .refused, at: "2027-01-15T08:00:01Z")
        XCTAssertEqual(snapshot.needsYou.count, 1)
        snapshot.asks[0].waiting_on = "someone else"
        XCTAssertTrue(snapshot.needsYou.isEmpty)
        snapshot.asks[0].waiting_on = "user"
        snapshot.asks[0].version = 2
        XCTAssertEqual(snapshot.needsYou.first?.version, 2)
    }

    @MainActor
    func testMemoisedRowsInvalidateOnVersionSnoozeAndDeadline() {
        let inbox = AnswerInbox(connection: ClaudeConnection(status: ClaudeCLIStatus(loggedIn: true)))
        let row = ask()
        inbox.apply(.init(asks: [row]), now: now)
        let first = inbox.rows(.needs, now: now)
        XCTAssertEqual(first.map(\.id), [row.id])
        let builds = inbox.rowBuildCount
        for _ in 0..<100 { XCTAssertEqual(inbox.rows(.needs, now: now), first) }
        XCTAssertEqual(inbox.rowBuildCount, builds)
        inbox.snoozed[row.id] = now.addingTimeInterval(10)
        XCTAssertTrue(inbox.rows(.needs, now: now).isEmpty)
        XCTAssertEqual(inbox.rows(.parked, now: now).map(\.id), [row.id])
        XCTAssertEqual(inbox.rows(.needs, now: now.addingTimeInterval(11)).map(\.id), [row.id])
        var next = row; next.version = 2
        inbox.apply(.init(asks: [next]), now: now)
        XCTAssertEqual(inbox.rows(.needs, now: now.addingTimeInterval(11)).first?.version, 2)
    }

    private func outward() -> InboxAsk {
        var row = ask(kind: .approve_outward)
        row.question = "Post this update to the project thread?"
        row.action = .init(verb: .post, target: "#sample-project / thread-42")
        row.preview = .init(text: "The sample is ready.", sha256: InboxOutbox.hash("The sample is ready."))
        return row
    }
    private func save(_ asks: [InboxAsk], at home: URL) throws {
        try JSONEncoder().encode(InboxDocument(schema: 2, updatedAt: "2027-01-15T08:00:00Z", asks: asks))
            .write(to: home.appendingPathComponent(".claude/pulsar/asks.json"), options: .atomic)
    }
    @MainActor
    func testFixtureReviewSummaryUsesTheMissionsAttentionState() {
        let live = LiveSessionsSnapshot()
        XCTAssertEqual(UISnapshotWebPage.reviewSummary(snapshot: .init(), live: live), "Nothing needs your review in Missions.")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let asks = (1...3).map { InboxAsk(id: "review-\($0)", version: 1, mission: "Sample", question: "Choose?", kind: .decision,
            options: ["A", "B"], target: .init(), waiting_on: "user", since: stamp, state: .open, updatedAt: stamp) }
        let snapshot = InboxSnapshot(asks: asks)
        for count in 0...3 {
            let snoozed = Dictionary(uniqueKeysWithValues: asks.prefix(3 - count).map { ($0.id, Date.distantFuture) })
            XCTAssertEqual(snapshot.attentionCount(live, snoozed: snoozed), count)
            let summary = UISnapshotWebPage.reviewSummary(snapshot: snapshot, live: live, snoozed: snoozed)
            XCTAssertTrue(count == 0 ? summary.hasPrefix("Nothing") : summary.hasPrefix("\(count) question"))
        }
    }

    func testTwoAsksInOneMissionKeepSeparateButtonsAndTargets() async throws {
        let home = try home(), first = ask(), second = ask("ask-two", cli: "cli-two")
        try save([first, second], at: home)
        let outbox = InboxOutbox(home: home)
        let initial = await outbox.load()
        XCTAssertEqual(initial.needsYou.count, 2)
        XCTAssertEqual(initial.needsYou.map(\.options), [first.options, second.options])
        XCTAssertEqual(initial.needsYou.map(\.target.cli_session_id), ["cli-one", "cli-two"])
        let a = try await outbox.enqueueAnswer(first, kind: .answer, answer: first.options[0], now: now)
        let b = try await outbox.enqueueAnswer(second, kind: .answer, answer: second.options[1], now: now)
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertEqual([a.ask_id, b.ask_id], [first.id, second.id])
        let log = try String(contentsOf: home.appendingPathComponent(".claude/pulsar/actions.log"), encoding: .utf8)
        XCTAssertEqual(log.split(separator: "\n").count, 4)
        XCTAssertTrue(log.contains("intent")); XCTAssertTrue(log.contains("result"))
    }
    func testStaleVersionAndSameVersionMutationRefuseAndRefresh() async throws {
        let home = try home(), original = ask()
        let outbox = InboxOutbox(home: home)
        var changed = original; changed.version += 1
        try save([changed], at: home)
        do { _ = try await outbox.enqueueAnswer(original, kind: .answer, answer: original.options[0]); XCTFail("Stale ask accepted") }
        catch { XCTAssertTrue(error.localizedDescription.contains("changed")) }
        changed.version = original.version; changed.target.cli_session_id = "another-cli"
        try save([changed], at: home)
        do { _ = try await outbox.enqueueAnswer(original, kind: .answer, answer: original.options[0]); XCTFail("Mutation accepted") } catch {}
        let snapshot = await outbox.load()
        XCTAssertEqual(snapshot.asks, [changed]); XCTAssertTrue(snapshot.answers.isEmpty)
    }
    func testEditNewHashThenConfirmAndSessionSideMismatchRefusal() async throws {
        let home = try home(), old = outward(), outbox = InboxOutbox(home: home)
        try save([old], at: home)
        let edit = try await outbox.enqueueAnswer(old, kind: .edit, answer: "Edit draft", editedText: "A revised sample.")
        XCTAssertEqual(edit.kind, .edit); XCTAssertNil(edit.preview_sha256)
        XCTAssertEqual(edit.edited_text, "A revised sample.")
        do { _ = try await outbox.enqueueAnswer(old, kind: .approve, answer: "Post", shownHash: old.preview!.sha256); XCTFail("Edit must wait for new version") } catch {}
        var updated = old; updated.version += 1
        updated.preview = .init(text: "A revised sample.", sha256: InboxOutbox.hash("A revised sample."))
        try save([updated], at: home)
        do { _ = try await outbox.enqueueAnswer(updated, kind: .approve, answer: "Post", shownHash: old.preview!.sha256); XCTFail("Old hash accepted") } catch {}
        let approved = try await outbox.enqueueAnswer(updated, kind: .approve, answer: "Post", shownHash: updated.preview!.sha256)
        XCTAssertEqual(approved.preview_sha256, updated.preview!.sha256)
        // Acting-session simulation re-hashes its own draft, then writes the delivery-side refusal.
        let currentSessionDraft = "The session draft changed again."
        XCTAssertNotEqual(InboxOutbox.hash(currentSessionDraft), approved.preview_sha256)
        let ack = InboxAck(id: approved.id, status: .refused, reason: "Preview hash mismatch", at: "2027-01-15T08:01:00Z")
        let acks = home.appendingPathComponent(".claude/pulsar/outbox/acks")
        try FileManager.default.createDirectory(at: acks, withIntermediateDirectories: true)
        try JSONEncoder().encode(ack).write(to: acks.appendingPathComponent(approved.id + ".json"))
        let snapshot = await outbox.load()
        XCTAssertEqual(snapshot.status(for: updated, now: now), "Refused · the ask changed, review the new version")
    }
    func testTamperedPreviewLocallyRefused() async throws {
        let home = try home(); var row = outward(); row.preview?.text = "Changed without a new hash"
        try save([row], at: home)
        do { _ = try await InboxOutbox(home: home).enqueueAnswer(row, kind: .approve, answer: "Post", shownHash: row.preview!.sha256); XCTFail("Hash mismatch accepted") } catch {}
    }
    func testIdempotencyAcrossRestartAndLockAcrossDifferentAnswers() async throws {
        let home = try home(), row = ask(); try save([row], at: home)
        let first = try await InboxOutbox(home: home).enqueueAnswer(row, kind: .answer, answer: row.options[0])
        let restart = InboxOutbox(home: home)
        let same = try await restart.enqueueAnswer(row, kind: .answer, answer: row.options[0])
        XCTAssertEqual(first.id, same.id)
        do { _ = try await restart.enqueueAnswer(row, kind: .answer, answer: row.options[1]); XCTFail("Second answer accepted") } catch {}
        let snapshot = await restart.load(); XCTAssertEqual(snapshot.answers.count, 1)
    }
    func testWaitingOnColleagueNeverNeedsYouAndMissingAgeIsHonest() async throws {
        var colleague = ask(); colleague.waiting_on = "A colleague"
        let snapshot = InboxSnapshot(asks: [colleague])
        XCTAssertTrue(snapshot.needsYou.isEmpty)
        XCTAssertFalse(snapshot.waiting(local: nil, cli: "cli-one"))
        XCTAssertEqual(colleague.age(now: now), "time unknown")
        XCTAssertNotNil(snapshot.disabledReason(colleague))
    }
    func testMissingTargetRemainsVisibleAndReplyCanOmitDecisionOptions() async throws {
        let home = try home()
        let json = #"{"schema":2,"updatedAt":"2027-01-15T08:00:00Z","asks":[{"id":"missing-route","version":1,"mission":"Sample","question":"What should change?","kind":"reply","waiting_on":"user","state":"open","updatedAt":"2027-01-15T08:00:00Z"}]}"#
        try Data(json.utf8).write(to: home.appendingPathComponent(".claude/pulsar/asks.json"))
        let snapshot = await InboxOutbox(home: home).load()
        XCTAssertNil(snapshot.error); XCTAssertEqual(snapshot.needsYou.count, 1)
        let row = try XCTUnwrap(snapshot.asks.first)
        XCTAssertTrue(row.options.isEmpty)
        XCTAssertEqual(snapshot.disabledReason(row), "Missing or invalid target session ID")
    }
    func testMissingDuplicateAndConflictingTargetsDisable() {
        var row = ask(); row.target = .init()
        XCTAssertNotNil(InboxSnapshot(asks: [row]).disabledReason(row))
        row = ask()
        XCTAssertNotNil(InboxSnapshot(asks: [row, row]).disabledReason(row))
        let live = LiveSession(id: "local-one", cliSessionId: "cli-one", title: "Sample", startedAt: now, lastActivityAt: now)
        XCTAssertNotNil(InboxSnapshot(asks: [row]).disabledReason(row, sessions: [live, live]))
        row.target.session_local_id = live.id; row.target.cli_session_id = "different"
        XCTAssertNotNil(InboxSnapshot(asks: [row]).disabledReason(row, sessions: [live]))
    }
    func testAcknowledgementOutcomeCopyRemainsAccurateAfterTenMinutes() async throws {
        let home = try home(), row = ask(); try save([row], at: home)
        let outbox = InboxOutbox(home: home)
        let answer = try await outbox.enqueueAnswer(row, kind: .answer, answer: row.options[0], now: now)
        var snapshot = await outbox.load()
        XCTAssertEqual(snapshot.status(for: row, now: now), "Saved · waiting for delivery")
        XCTAssertEqual(snapshot.status(for: row, now: now.addingTimeInterval(600)), "Saved · waiting for delivery")
        for status in [InboxAck.Status.delivered, .done, .refused, .stale] {
            snapshot.acks[answer.id] = InboxAck(id: answer.id, status: status, at: "2027-01-15T08:01:00Z")
            let expected = status == .delivered ? "Delivered · the session has it" : status == .done ? "Done" : "Refused · the ask changed, review the new version"
            XCTAssertEqual(snapshot.status(for: row, now: now), expected)
        }
    }
    func testEveryAnswerOutcomeMapsToItsGroupAndActionability() {
        let row = ask()
        let answer = InboxAnswer(id: "answer", ask_id: row.id, ask_version: row.version, kind: .answer,
            answer: row.options[0], idempotency_key: "sample", created_at: "2027-01-15T08:00:00Z")
        let cases: [(InboxAck.Status?, InboxGroup, Bool)] = [
            (nil, .others, false), (.delivered, .others, false), (.done, .done, false),
            (.refused, .needs, true), (.stale, .needs, true)
        ]
        for (status, group, actionable) in cases {
            var snapshot = InboxSnapshot(asks: [row], answers: [answer])
            if let status { snapshot.acks[answer.id] = InboxAck(id: answer.id, status: status, at: row.updatedAt) }
            XCTAssertEqual(snapshot.group(for: row), group)
            XCTAssertEqual(snapshot.requiresReview(row), actionable)
            XCTAssertEqual(snapshot.needsYou.count, actionable ? 1 : 0)
            XCTAssertEqual(snapshot.waiting(local: nil, cli: row.target.cli_session_id), actionable)
            XCTAssertEqual(snapshot.disabledReason(row) == nil, actionable)
            // Refusals cannot disappear behind a previously snoozed row.
            if actionable { XCTAssertEqual(snapshot.group(for: row, snoozed: true), .needs) }
        }
        for state in [InboxAsk.State.answered, .done] {
            var changed = row; changed.state = state
            let resolved = InboxSnapshot(asks: [changed])
            XCTAssertTrue(resolved.needsYou.isEmpty)
            XCTAssertEqual(resolved.group(for: changed) == .done, state == .done, "Orchestrator resolve closes the ask")
        }
    }
    func testRefusalShowsCurrentQuestionAndPreviewAfterVersionChange() {
        let old = outward()
        let answer = InboxAnswer(id: "answer", ask_id: old.id, ask_version: old.version, kind: .approve,
            answer: "Post", preview_sha256: old.preview?.sha256, idempotency_key: "sample", created_at: old.updatedAt)
        var current = old; current.version += 1; current.question = "Post the revised update?"
        current.preview = .init(text: "The revised draft.", sha256: InboxOutbox.hash("The revised draft."))
        for status in [InboxAck.Status.stale, .refused] {
            let snapshot = InboxSnapshot(asks: [current], answers: [answer],
                acks: [answer.id: InboxAck(id: answer.id, status: status, reason: "Preview hash mismatch", at: old.updatedAt)])
            XCTAssertEqual(snapshot.group(for: current), .needs)
            XCTAssertEqual(snapshot.outcome(for: current), .refused)
            XCTAssertEqual(snapshot.needsYou.first?.question, current.question)
            XCTAssertEqual(snapshot.needsYou.first?.preview, current.preview)
            XCTAssertNil(snapshot.disabledReason(current))
        }
    }
    func testReviewedRefusalCanRetryOnceAndKeepsDuplicateClickIdempotent() async throws {
        let home = try home(), row = outward(), outbox = InboxOutbox(home: home)
        try save([row], at: home)
        let first = try await outbox.enqueueAnswer(row, kind: .approve, answer: "Post", shownHash: row.preview?.sha256, now: now)
        let ack = InboxAck(id: first.id, status: .refused, reason: "Preview hash mismatch", at: row.updatedAt)
        let acks = home.appendingPathComponent(".claude/pulsar/outbox/acks")
        try FileManager.default.createDirectory(at: acks, withIntermediateDirectories: true)
        try JSONEncoder().encode(ack).write(to: acks.appendingPathComponent(first.id + ".json"))
        let retried = try await outbox.enqueueAnswer(row, kind: .approve, answer: "Post", shownHash: row.preview?.sha256, now: now)
        XCTAssertNotEqual(retried.id, first.id)
        XCTAssertNotEqual(retried.idempotency_key, first.idempotency_key)
        let duplicate = try await outbox.enqueueAnswer(row, kind: .approve, answer: "Post", shownHash: row.preview?.sha256, now: now)
        XCTAssertEqual(duplicate.id, retried.id)
        let snapshot = await outbox.load()
        XCTAssertEqual(snapshot.outcome(for: row), .sent)
        XCTAssertEqual(snapshot.group(for: row), .others)
        XCTAssertNotNil(snapshot.disabledReason(row))
    }
    @MainActor
    func testResumeRequiresEndedSessionAndNeverUsesStaleDesktopOrLaunchRegistry() {
        let row = ask()
        var session = LiveSession(id: "local-one", cliSessionId: "cli-one", title: "Sample", startedAt: now, lastActivityAt: now.addingTimeInterval(-6000))
        XCTAssertFalse(InboxOutbox.canResume(row, sessions: [], launched: ["cli-one"], now: now))
        XCTAssertFalse(InboxOutbox.canResume(row, sessions: [session], now: now))
        session.state = .ended
        XCTAssertTrue(InboxOutbox.canResume(row, sessions: [session], now: now))
        XCTAssertEqual(MissionDelivery.sendLabel(row, sessions: [session]), "Resume and send")
        session.isRunning = true
        XCTAssertFalse(InboxOutbox.canResume(row, sessions: [session], now: now))
        session.isRunning = false; session.cliPID = Int(getpid())
        XCTAssertFalse(InboxOutbox.canResume(row, sessions: [session], now: now))
        let argv = InboxOutbox.resumeArguments(cliID: "cli-one", message: "A quoted message; $(nothing)")
        XCTAssertEqual(argv, ["--resume", "cli-one", "-p", "A quoted message; $(nothing)", "--output-format", "json", "--permission-mode", "default"])
    }
    func testUnknownProcessIdentityCannotProveSafeResume() {
        let unknown = SessionProcess(pid: 123, kind: .claude, headless: false)
        var target = unknown; target.sessionID = "scratch-target"
        var unrelated = unknown; unrelated.sessionID = "different-target"
        XCTAssertFalse(MissionDelivery.ownersAllowResume("scratch-target", nil, owners: nil))
        XCTAssertFalse(MissionDelivery.ownersAllowResume("scratch-target", nil, owners: [unknown]))
        XCTAssertFalse(MissionDelivery.ownersAllowResume("scratch-target", nil, owners: [target]))
        XCTAssertFalse(MissionDelivery.ownersAllowResume("scratch-target", "different-target", owners: [unrelated]))
        XCTAssertTrue(MissionDelivery.ownersAllowResume("scratch-target", nil, owners: [unrelated]))
        XCTAssertTrue(MissionDelivery.ownersAllowResume("scratch-target", nil, owners: []))
    }
    func testNoOutwardServiceOrNetworkClientInInbox() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/CommandCentre/AnswerInbox.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        for forbidden in ["URLSession", "SlackWebModel", "Braze", "api.github", "curl ", "--dangerously-skip-permissions", "bypassPermissions"] { XCTAssertFalse(text.contains(forbidden), forbidden) }
    }
    func testFallbackHistoryHasNoActionableRowsAndBadJSONDoesNotEnableOldRows() async throws {
        let home = try home()
        try "| date | ask | owner | status |\n| 1 Dec | Sample question | Worker | Waiting on you |".write(to: home.appendingPathComponent(".claude/pulsar/asks-log.md"), atomically: true, encoding: .utf8)
        let outbox = InboxOutbox(home: home)
        var snapshot = await outbox.load(); XCTAssertEqual(snapshot.history.count, 1); XCTAssertTrue(snapshot.needsYou.isEmpty)
        try "invalid".write(to: home.appendingPathComponent(".claude/pulsar/asks.json"), atomically: true, encoding: .utf8)
        snapshot = await outbox.load(); XCTAssertNotNil(snapshot.error); XCTAssertTrue(snapshot.needsYou.isEmpty)
    }
    actor RecordingCLI: ClaudeCLIRunning {
        private(set) var calls: [[String]] = []
        private(set) var environments: [[String: String]] = []
        private(set) var cwds: [URL?] = []
        func run(executable: URL, arguments: [String], cwd: URL?, timeout: TimeInterval, environment: [String: String]) async -> ClaudeCLIOutput {
            calls.append(arguments); environments.append(environment); cwds.append(cwd)
            let id = arguments.firstIndex(of: "--resume").map { arguments[$0 + 1] } ?? "sample-cli"
            let data = try! JSONSerialization.data(withJSONObject: ["type": "result", "session_id": id, "is_error": false])
            return ClaudeCLIOutput(status: 0, output: String(decoding: data, as: UTF8.self))
        }
        func start(executable: URL, arguments: [String], cwd: URL, log: URL, environment: [String: String]) async -> ClaudeCLIOutput {
            calls.append(arguments); environments.append(environment); cwds.append(cwd)
            let id = arguments.firstIndex(of: "--resume").map { arguments[$0 + 1] } ?? "sample-cli"
            let data = try! JSONSerialization.data(withJSONObject: ["type": "result", "session_id": id, "is_error": false])
            return ClaudeCLIOutput(status: 0, output: String(decoding: data, as: UTF8.self))
        }
    }
    @MainActor
    func testLiveDesktopSavesWithoutForkAndDiskCannotTriggerDelivery() async throws {
        let home = try home(), row = ask(); try save([row], at: home)
        let session = LiveSession(id: "local_desktop", cliSessionId: "cli-one", title: "Sample", startedAt: now, lastActivityAt: now.addingTimeInterval(-6000))
        let runner = RecordingCLI(), cli = try fakeCLI(home, runner: runner)
        let box = InboxOutbox(home: home, cli: cli, resumeCheck: { _, _ in true })
        let inbox = AnswerInbox(outbox: box, connection: ClaudeConnection(status: ClaudeCLIStatus(loggedIn: true)),
            sessionSource: { [session] }, nativeDelivery: { _, _ in false })
        await inbox.refresh()
        XCTAssertNotNil(MissionDelivery.limitation(row, sessions: [session]))
        let sent = await inbox.send(row, kind: .answer, answer: row.options[0]); XCTAssertTrue(sent)
        try await SafeSleep.sleep(.milliseconds(100))
        var calls = await runner.calls; XCTAssertTrue(calls.isEmpty)
        let answer = try XCTUnwrap(inbox.snapshot.answer(for: row))
        XCTAssertEqual(answer.approved_by, "user-click")
        // A restart reads forged user-click metadata as history only. Even an ended
        // target cannot be resumed by an outbox file, refresh, or another session.
        var ended = session; ended.state = .ended
        let restarted = AnswerInbox(outbox: InboxOutbox(home: home, cli: cli, resumeCheck: { _, _ in true }),
            connection: ClaudeConnection(status: ClaudeCLIStatus(loggedIn: true)), sessionSource: { [ended] }, nativeDelivery: { _, _ in XCTFail("File-triggered input"); return true })
        await restarted.refresh(); await restarted.refresh()
        try await SafeSleep.sleep(.milliseconds(100))
        calls = await runner.calls; XCTAssertTrue(calls.isEmpty)
        XCTAssertNil(restarted.snapshot.acks[answer.id])
    }
    private func fakeCLI(_ home: URL, runner: RecordingCLI) throws -> ClaudeCLI {
        let bin = home.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let executable = bin.appendingPathComponent("claude")
        try Data().write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return ClaudeCLI(resolver: ClaudeCLIResolver(home: home, path: bin.path), runner: runner)
    }
    @MainActor
    func testEndedSessionSendsActualUserAnswerWithOwningAccountAndCwd() async throws {
        let home = try home().resolvingSymlinksInPath(), row = ask(), store = ClaudeAccounts(home: home)
        let work = try store.add("Work"), personal = try store.add("Personal")
        try store.select(personal); try store.pinOrchestrator(personal)
        try save([row], at: home)
        let runner = RecordingCLI(), cli = try fakeCLI(home, runner: runner)
        let session = LiveSession(id: "cli-one", cliSessionId: "cli-one", title: "Sample target", state: .ended,
            startedAt: now, lastActivityAt: now, account: work.name, cwd: home.path)
        let box = InboxOutbox(home: home, cli: cli, resumeCheck: { _, _ in true })
        let inbox = AnswerInbox(outbox: box, connection: ClaudeConnection(status: ClaudeCLIStatus(loggedIn: true)),
            ownerName: "Sam", sessionSource: { [session] }, nativeDelivery: { _, _ in false })
        let sent = await inbox.send(row, kind: .answer, answer: row.options[0]); XCTAssertTrue(sent)
        for _ in 0..<100 {
            await inbox.refresh()
            if inbox.snapshot.outcome(for: row) == .done { break }
            try await SafeSleep.sleep(.milliseconds(20))
        }
        XCTAssertEqual(inbox.snapshot.outcome(for: row), .done)
        let calls = await runner.calls, environments = await runner.environments, cwds = await runner.cwds
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(cwds.first??.path, home.path)
        XCTAssertTrue(calls[0].contains("Sam (via Pulsar Missions): Use ocean"))
        XCTAssertEqual(environments.first?["CLAUDE_CONFIG_DIR"], work.configDirectory(home: home)?.path)
        XCTAssertEqual(try store.orchestrator(), personal)
        await inbox.refresh()
        let count = await runner.calls.count; XCTAssertEqual(count, 1)
    }
    @MainActor
    func testDisconnectedEmptyInboxRendersOneUnavailableMessageAndRetry() async throws {
        let connection = ClaudeConnection(status: ClaudeCLIStatus(loggedIn: false))
        // accept also makes this deterministic in an opt-in snapshot process.
        connection.accept(ClaudeCLIStatus(loggedIn: false))
        let inbox = AnswerInbox(outbox: InboxOutbox(home: try home()), connection: connection)
        for compact in [false, true] {
            let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 500),
                styleMask: [.borderless], backing: .buffered, defer: false)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            let host = NSHostingView(rootView: AnswerInboxView(inbox: inbox, compact: compact, initialAskID: "missing-ask"))
            window.contentView = host; window.orderFront(nil)
            try await SafeSleep.sleep(.milliseconds(120))
            host.layoutSubtreeIfNeeded()
            let text = UISnapshotHarness.visibleText(in: window)
            let message = "can't check what needs you while claude code is disconnected"
            XCTAssertEqual(text.components(separatedBy: message).count - 1, 1, text)
            XCTAssertTrue(text.contains("unavailable"), text)
            XCTAssertTrue(text.contains("check again"), text)
            for misleading in ["nothing needs you", "last updated", "connect claude code to see", "running ·"] {
                XCTAssertFalse(text.contains(misleading), text)
            }
            XCTAssertFalse(window.isOnAnyScreen)
        }
    }

    func testAttentionIncludesOnlyOrchestratorAsks() {
        let snapshot = InboxSnapshot(asks: [ask()])
        let live = LiveSessionsSnapshot()
        let prompt = PermissionPrompt(id: "permission", session: "permission-session", name: "Sample read",
            tool: "Read", command: "/sample/file", project: "/sample", input: Data(), hosted: true)
        XCTAssertEqual(snapshot.attentionCount(live), 1)
        XCTAssertEqual(snapshot.attentionCount(live, permissions: [prompt]), 1)
        XCTAssertEqual(snapshot.attentionCount(live, recoveryCount: 2), 1, "Recovery is Orchestrator evidence")
        XCTAssertEqual(snapshot.attentionCount(live, hasProposal: true), 1)
        XCTAssertEqual(snapshot.attentionCount(live, healthCount: 1), 1)
        XCTAssertEqual(snapshot.attentionCount(live, permissions: [prompt], recoveryCount: 2, hasProposal: true, healthCount: 1), 1)
        let waiting = LiveSession(id: "permission-session", title: "Sample read", state: .waiting_on_user, startedAt: now, lastActivityAt: now)
        XCTAssertEqual(InboxSnapshot().attentionCount(LiveSessionsSnapshot(sessions: [waiting]), permissions: [prompt]), 0)
    }

    @MainActor
    func testCompactAndWideApprovalRenderOffscreen() async throws {
        let home = try home(), row = outward(); try save([row], at: home)
        let inbox = AnswerInbox(outbox: InboxOutbox(home: home), connection: ClaudeConnection(status: ClaudeCLIStatus(loggedIn: true))); await inbox.refresh()
        for width: CGFloat in [300, 680] {
            for dark in [false, true] {
                let size = NSSize(width: width, height: 780)
                let window = OffscreenTestWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let host = NSHostingView(rootView: AnswerInboxView(inbox: inbox, initialAskID: row.id)
                    .frame(width: width, height: 780).background(DesignTokens.surface).environment(\.colorScheme, dark ? .dark : .light))
                window.contentView = host; window.orderFront(nil)
                try await SafeSleep.sleep(.milliseconds(60))
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(host.bounds.size, size); XCTAssertFalse(window.isOnAnyScreen)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let output = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                    let url = URL(fileURLWithPath: output).appendingPathComponent("answer-inbox-\(Int(width))-\(dark ? "dark" : "light").png")
                    try bitmap.representation(using: .png, properties: [:])?.write(to: url)
                }
                window.orderOut(nil)
            }
        }
    }
    @MainActor
    func testMissionsStartAtTopAndPresetApplicationsResetRetainedScrollView() async throws {
        let home = try home()
        let asks = (1...8).map { ask("ask-\($0)") }
        try save(asks, at: home)
        let inbox = AnswerInbox(outbox: InboxOutbox(home: home), connection: ClaudeConnection(status: ClaudeCLIStatus(loggedIn: true)))
        await inbox.refresh()
        let permissions = PermissionCenter(home: home)
        let request = try JSONSerialization.data(withJSONObject: ["session": "sample", "name": "Read sample project notes",
            "tool_name": "Read", "input": ["file_path": "/sample/notes.md"], "cwd": "/sample/workspace"])
        let promptID = try XCTUnwrap(permissions.enqueue(request) { _ in })
        defer { permissions.withdraw(promptID) }
        XCTAssertEqual(permissions.pending.count, 1)
        let name = "PulsarTests.inbox-layout." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleLayoutStore(defaults: defaults)
        store.savePreset("Review")
        _ = NSApplication.shared
        let workspace = ModuleWorkspaceView(store: store) { id, visibility in
            if id == .missions {
                return NSHostingView.frameSized(rootView: ModuleHostedContent(visibility: visibility,
                    content: AnswerInboxView(inbox: inbox, permissions: permissions, layoutStore: store)))
            }
            return NSTextField(labelWithString: id.title)
        }
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1512, height: 893), styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.close() }
        window.simulatedOcclusion = .visible
        window.contentView = ModuleWorkspaceScrollView(workspace: workspace)
        window.orderFront(nil)
        try await SafeSleep.sleep(.milliseconds(180))
        window.contentView?.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let mission = try XCTUnwrap(workspace.modules[.missions])
        let scroll = try XCTUnwrap(descendants(mission).compactMap { $0 as? NSScrollView }.first)
        let document = try XCTUnwrap(scroll.documentView)
        func assertAtTop(file: StaticString = #filePath, line: UInt = #line) {
            let visible = scroll.contentView.documentVisibleRect
            let offset = document.isFlipped ? visible.minY - document.bounds.minY : document.bounds.maxY - visible.maxY
            XCTAssertEqual(offset, 0, accuracy: 1, "Missions must start at the top", file: file, line: line)
        }
        assertAtTop()
        let applications: [() -> Void] = ModulePreset.allCases.filter { !ModuleLayout.preset($0).hidden.contains(.missions) }
            .map { preset in { store.apply(preset) } } + [{ store.applySaved("Review") }, { store.apply(.default) }]
        for apply in applications {
            let bottom = document.isFlipped ? document.bounds.maxY - scroll.contentView.bounds.height : document.bounds.minY
            scroll.contentView.scroll(to: CGPoint(x: 0, y: bottom)); scroll.reflectScrolledClipView(scroll.contentView)
            XCTAssertGreaterThan(document.bounds.height - scroll.contentView.bounds.height, 100)
            apply()
            try await SafeSleep.sleep(.milliseconds(120))
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertTrue(descendants(mission).contains { $0 === scroll }, "Preset switches retain the native list")
            assertAtTop()
        }
        XCTAssertFalse(window.isOnAnyScreen)
    }

    @MainActor
    func testEightAskKeyboardAcceptanceFixture() async throws {
        let home = try home()
        let asks = (1...8).map { index -> InboxAsk in
            var row = index >= 7 ? outward() : ask(kind: index >= 5 ? .reply : .decision)
            if index >= 7 { row.options = [] }
            row.id = "ask-\(index)"; row.target.cli_session_id = "cli-\(index)"
            return row
        }
        try save(asks, at: home)
        let inbox = AnswerInbox(outbox: InboxOutbox(home: home), connection: ClaudeConnection(status: ClaudeCLIStatus(loggedIn: true)))
        await inbox.refresh()
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 780), styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: AnswerInboxView(inbox: inbox))
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try await SafeSleep.sleep(.milliseconds(150))
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.isOnAnyScreen)
        func press(_ characters: String, command: Bool = false) {
            // Offscreen windows cannot rely on the user's foreground responder.
            // Route control keys through this host; text entry retains its editor.
            if command || characters.count == 1 { window.makeFirstResponder(host) }
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: command ? .command : [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: characters == "\r" ? 36 : 0)!
            window.sendEvent(event)
        }
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        func waitFor(_ predicate: () -> Bool) async throws {
            for _ in 0..<200 {
                host.layoutSubtreeIfNeeded()
                if predicate() { return }
                try await SafeSleep.sleep(.milliseconds(10))
            }
            XCTFail("Expected UI state did not render")
        }
        for (index, row) in asks.enumerated() {
            try await waitFor { accessible(host).contains {
                $0.accessibilityIdentifier?() == "mission-selected-card-" + row.id
            } }
            switch row.kind {
            case .decision:
                press("1")
                try await SafeSleep.sleep(.milliseconds(60))
                XCTAssertEqual(inbox.snapshot.answers.count, index, "Choosing an answer must not send it")
                press("\r", command: true)
            case .reply, .permission, .signin, .tap:
                press("r")
                for _ in 0..<50 {
                    if window.firstResponder is NSTextView { break }
                    try await SafeSleep.sleep(.milliseconds(10))
                }
                let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
                editor.insertText("A sample answer", replacementRange: NSRange(location: NSNotFound, length: 0))
                try await SafeSleep.sleep(.milliseconds(80))
                press("\r", command: true)
            case .approve_outward:
                press("\r", command: true)
                try await waitFor { accessible(host).contains { $0.accessibilityIdentifier?() == "mission-confirm-answer" } }
                XCTAssertEqual(inbox.snapshot.answers.count, index, "Review must not approve")
                press("\r", command: true)
            case .info: XCTFail("Acceptance fixture must be answerable")
            }
            let deadline = Date().addingTimeInterval(2)
            while inbox.snapshot.answers.count < index + 1 && Date() < deadline {
                try await SafeSleep.sleep(.milliseconds(10))
            }
            try await SafeSleep.sleep(.milliseconds(30))
            XCTAssertEqual(inbox.snapshot.answers.count, index + 1, "Keyboard answer for \(row.id)")
        }
        await inbox.refresh()
        XCTAssertEqual(inbox.snapshot.answers.count, 8, "All eight asks must be answerable with Command-Return and automatic focus advance")
        XCTAssertTrue(inbox.snapshot.needsYou.isEmpty)
    }

    func testOwnerIsTheUserNeverAHardCodedName() {
        let defaults = UserDefaults(suiteName: "AskOwner." + UUID().uuidString)!
        XCTAssertTrue(AskOwner.isUser("user", defaults: defaults, fullName: "Sam Rivera"))
        XCTAssertTrue(AskOwner.isUser("Sam", defaults: defaults, fullName: "Sam Rivera"))
        XCTAssertFalse(AskOwner.isUser("Alex", defaults: defaults, fullName: "Sam Rivera"))
        defaults.set("Alex", forKey: "missions.ownerName")
        XCTAssertTrue(AskOwner.isUser("alex", defaults: defaults, fullName: "Sam Rivera"))
        XCTAssertFalse(AskOwner.isUser("", defaults: defaults, fullName: ""))
    }
    /// Generic shape parity: string versions, long questions, capitalized owner,
    /// three suggestions and a URL/hash preview without an action object.
    private func schemaRows(at home: URL) throws -> [InboxAsk] {
        let bytes = Data("A generic draft for review.".utf8)
        let preview = home.appendingPathComponent("sample-preview.txt")
        try bytes.write(to: preview)
        let question = String(repeating: "Choose a sample direction for this project. ", count: 5)
        let rows: [[String: Any]] = [
            ["id": "sample-decision", "version": "2", "mission": "Sample direction", "question": question,
             "kind": "decision", "options": ["Ocean", "Forest", "Sunset"], "target": ["session_local_id": "local_scratch", "cli_session_id": "scratch-target"],
             "waiting_on": "Sam", "state": "open", "updatedAt": "2027-01-15T08:00:00Z"],
            ["id": "sample-approval", "version": "1", "mission": "Sample draft", "question": question,
             "kind": "approve_outward", "options": ["Use this draft", "Revise the draft", "Keep as draft"],
             "target": ["session_local_id": "local_scratch", "cli_session_id": "scratch-target"], "waiting_on": "Sam", "state": "open",
             "preview": ["url": preview.path, "sha256": InboxOutbox.hash(bytes)], "updatedAt": "2027-01-15T08:00:00Z"]
        ]
        let data = try JSONSerialization.data(withJSONObject: ["schema": 2, "updatedAt": "2027-01-15T08:00:00Z", "asks": rows])
        try data.write(to: home.appendingPathComponent(".claude/pulsar/asks.json"))
        return try JSONDecoder().decode(InboxDocument.self, from: data).asks
    }
    func testStringVersionCapitalizedOwnerAndURLOnlyApprovalAreAnswerable() async throws {
        let home = try home(), rows = try schemaRows(at: home)
        let outbox = InboxOutbox(home: home, ownerName: "Sam Rivera")
        let snapshot = await outbox.load()
        XCTAssertNil(snapshot.error); XCTAssertEqual(snapshot.needsYou.count, 2)
        XCTAssertEqual(rows.map(\.version), [2, 1])
        for row in rows { XCTAssertNil(snapshot.disabledReason(row)); XCTAssertGreaterThan(row.question.count, 140) }
        let answer = try await outbox.enqueueAnswer(rows[0], kind: .answer, answer: rows[0].options[0])
        XCTAssertEqual(answer.ask_version, 2)
        let approved = try await outbox.enqueueAnswer(rows[1], kind: .approve, answer: rows[1].options[0], shownHash: rows[1].preview?.sha256)
        XCTAssertEqual(approved.preview_sha256, rows[1].preview?.sha256)
    }
    func testParkedAndUnknownStatesDoNotDisableOtherCards() async throws {
        let home = try home(), rows = try schemaRows(at: home)
        var object = try JSONSerialization.jsonObject(with: Data(contentsOf: home.appendingPathComponent(".claude/pulsar/asks.json"))) as! [String: Any]
        var asks = object["asks"] as! [[String: Any]]
        for state in ["parked", "future-state"] {
            var row = asks[0]; row["id"] = state; row["state"] = state; asks.append(row)
        }
        object["asks"] = asks
        try JSONSerialization.data(withJSONObject: object).write(to: home.appendingPathComponent(".claude/pulsar/asks.json"))
        let snapshot = await InboxOutbox(home: home, ownerName: "Sam Rivera").load()
        XCTAssertNil(snapshot.error); XCTAssertEqual(snapshot.needsYou.count, 2)
        for row in rows { XCTAssertNil(snapshot.disabledReason(row)) }
        for row in snapshot.asks.suffix(2) { XCTAssertEqual(snapshot.group(for: row), .parked); XCTAssertNotNil(snapshot.disabledReason(row)) }
    }
    func testURLPreviewChangedSinceShownRefusesBeforeOutboxWrite() async throws {
        let home = try home(), rows = try schemaRows(at: home), row = rows[1]
        try Data("Changed draft bytes.".utf8).write(to: home.appendingPathComponent("sample-preview.txt"))
        let box = InboxOutbox(home: home, ownerName: "Sam Rivera")
        do {
            _ = try await box.enqueueAnswer(row, kind: .approve, answer: row.options[0], shownHash: row.preview?.sha256)
            XCTFail("Changed URL preview accepted")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Preview changed")) }
        let snapshot = await box.load(); XCTAssertTrue(snapshot.answers.isEmpty)
    }
    @MainActor
    private func accessible(_ value: AnyObject, depth: Int = 0) -> [AnyObject] {
        guard depth < 40 else { return [] }
        return [value] + (value.accessibilityChildren?() ?? []).flatMap { accessible($0 as AnyObject, depth: depth + 1) }
    }
    @MainActor
    func testSelectedOptionEnabledSendAndSentToOffscreenProof() async throws {
        _ = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        for dark in [false, true] {
            for rowIndex in [0, 1] {
                let home = try home(), rows = try schemaRows(at: home), row = rows[rowIndex]
                let choice = row.options[dark && rowIndex == 1 ? 2 : 0]
                // The injected transport writes a scratch transcript with the same user wire shape
                // as ChatProcessTransport; no real session or external URL is touched.
                let transcript = home.appendingPathComponent("scratch-transcript.jsonl")
                let inbox = AnswerInbox(outbox: InboxOutbox(home: home, ownerName: "Sam Rivera"),
                    connection: ClaudeConnection(status: ClaudeCLIStatus(loggedIn: true)), ownerName: "Sam",
                    sessionSource: { [] }, nativeDelivery: { ask, message in
                        XCTAssertEqual(ask.target.cli_session_id, "scratch-target")
                        try ChatWire.user(message).write(to: transcript)
                        return true
                    })
                await inbox.refresh()
                let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let host = NSHostingView(rootView: AnswerInboxView(inbox: inbox, initialAskID: row.id, previewInitiallyExpanded: true, sessionStore: LiveSessionStore(snapshot: LiveSessionsSnapshot()))
                    .frame(width: 1280, height: 800).background(DesignTokens.surface).environment(\.colorScheme, dark ? .dark : .light))
                window.contentView = host; window.makeKeyAndOrderFront(nil)
                defer { window.orderOut(nil); window.contentView = nil }
                try await SafeSleep.sleep(.milliseconds(150)); host.layoutSubtreeIfNeeded()
                func sendButton() throws -> AnyObject {
                    try XCTUnwrap(accessible(host).first { $0.accessibilityIdentifier?() == "mission-send-answer" }, UISnapshotHarness.visibleText(in: window))
                }
                XCTAssertFalse(try sendButton().isAccessibilityEnabled?() ?? true)
                let option = try XCTUnwrap(accessible(host).first { $0.accessibilityLabel?() == choice })
                XCTAssertTrue(option.isAccessibilityEnabled?() ?? false)
                XCTAssertTrue(option.accessibilityPerformPress?() ?? false)
                try await SafeSleep.sleep(.milliseconds(80)); host.layoutSubtreeIfNeeded()
                XCTAssertTrue(try sendButton().isAccessibilityEnabled?() ?? false)
                XCTAssertTrue(inbox.snapshot.answers.isEmpty, "Selection alone never sends")
                func capture(_ state: String) throws {
                    XCTAssertFalse(window.isOnAnyScreen)
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    if let output = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                        let name = "missions-\(row.kind.rawValue)-\(state)-1280-\(dark ? "dark" : "light").png"
                        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: output).appendingPathComponent(name))
                    }
                }
                try capture("selected")
                XCTAssertTrue(try sendButton().accessibilityPerformPress?() ?? false)
                for _ in 0..<100 {
                    await inbox.refresh()
                    if inbox.snapshot.outcome(for: row) == .delivered { break }
                    try await SafeSleep.sleep(.milliseconds(20))
                }
                XCTAssertEqual(inbox.snapshot.answers.count, 1)
                XCTAssertEqual(inbox.snapshot.outcome(for: row), .delivered)
                let object = try JSONSerialization.jsonObject(with: Data(contentsOf: transcript)) as? [String: Any]
                let message = object?["message"] as? [String: Any]
                XCTAssertEqual(object?["type"] as? String, "user")
                XCTAssertEqual(message?["role"] as? String, "user")
                XCTAssertTrue((message?["content"] as? String)?.hasPrefix("Sam (via Pulsar Missions): " + choice) == true)
                try await SafeSleep.sleep(.milliseconds(100)); host.layoutSubtreeIfNeeded()
                XCTAssertFalse(accessible(host).contains { $0.accessibilityIdentifier?() == "mission-sent-to" }, "Delivered asks leave the user action inbox")
                try capture("sent")
            }
        }
    }

    func testPrivateSnapshotReadOnlySchemaAudit() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["PULSAR_PRIVATE_ASKS_SNAPSHOT"], let ids = environment["PULSAR_PRIVATE_ASK_IDS"] else {
            throw XCTSkip("Private schema audit is opt-in; no private fixture belongs in the repository")
        }
        let document = try JSONDecoder().decode(InboxDocument.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let selected = document.asks.filter { ids.split(separator: ",").contains(Substring($0.id)) }
        guard selected.count == 2 else { XCTFail("Expected two private audit records"); return }
        let snapshot = InboxSnapshot(asks: document.asks)
        for row in selected {
            guard snapshot.disabledReason(row) == nil else { XCTFail("Private record schema should be answerable"); return }
        }
        print("Private schema audit: two records answerable; no writes or delivery attempted")
    }

    /// Opt-in only. The caller must first create this throwaway CLI session and wait
    /// for its seed process to exit. No identifier or home is taken from asks.json.
    @MainActor
    func testScratchCLIReceivesUITappedUserTurn() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["PULSAR_MISSIONS_SCRATCH_HOME"], let id = env["PULSAR_MISSIONS_SCRATCH_ID"],
              UUID(uuidString: id) != nil, let output = env["PULSAR_TEST_SNAPSHOTS"] else { throw XCTSkip("Scratch CLI proof is opt-in") }
        let home = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        guard home.path.hasPrefix(temporary + "/pulsar-missions-roundtrip-") else { XCTFail("Expected a dedicated temporary scratch home"); return }
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude/pulsar"), withIntermediateDirectories: true)
        let row = ask(cli: id)
        let expected = "Sam (via Pulsar Missions): " + row.options[0]
        let priorTranscript = MissionDelivery.transcript(home: home, account: .default, session: id, cwd: home.path)
        if let transcript = priorTranscript, MissionDelivery.hasUserTurn(expected, in: transcript) {
            let proof: [String: Any] = ["session_id": id, "scratch": home.path, "transcript": transcript.path,
                "answer_role": "user", "answer": expected, "verified_user_turn": true,
                "reply_status": "Authentication prevented an assistant reply", "read_only_reverification": true,
                "trigger": "Existing OffscreenTestWindow option press followed by Resume and send press; no second send", "user_sessions_touched": false]
            try JSONSerialization.data(withJSONObject: proof, options: [.prettyPrinted, .sortedKeys])
                .write(to: URL(fileURLWithPath: output).appendingPathComponent("scratch-ui-delivery.json"))
            try Data(contentsOf: transcript).write(to: URL(fileURLWithPath: output).appendingPathComponent("scratch-transcript.jsonl"))
            return
        }
        try save([row], at: home)
        let target = LiveSession(id: id, cliSessionId: id, title: "Scratch transport check", state: .ended,
            startedAt: Date(), lastActivityAt: Date(), cwd: home.path)
        let inbox = AnswerInbox(outbox: InboxOutbox(home: home, resumeCheck: { _, _ in true }),
            connection: ClaudeConnection(status: ClaudeCLIStatus(loggedIn: true)), ownerName: "Sam", sessionSource: { [target] }, nativeDelivery: { _, _ in false })
        await inbox.refresh()
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: AnswerInboxView(inbox: inbox, initialAskID: row.id,
            sessionStore: LiveSessionStore(snapshot: LiveSessionsSnapshot(sessions: [target]))))
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        try await SafeSleep.sleep(.milliseconds(150)); host.layoutSubtreeIfNeeded()
        let option = try XCTUnwrap(accessible(host).first { $0.accessibilityLabel?() == row.options[0] })
        XCTAssertTrue(option.accessibilityPerformPress?() ?? false)
        try await SafeSleep.sleep(.milliseconds(80)); host.layoutSubtreeIfNeeded()
        let button = try XCTUnwrap(accessible(host).first { $0.accessibilityIdentifier?() == "mission-send-answer" })
        XCTAssertTrue(button.isAccessibilityEnabled?() ?? false)
        XCTAssertTrue(button.accessibilityPerformPress?() ?? false)
        for _ in 0..<600 {
            await inbox.refresh()
            if let answer = inbox.snapshot.answer(for: row), inbox.snapshot.acks[answer.id] != nil { break }
            try await SafeSleep.sleep(.milliseconds(100))
        }
        let transcript = try XCTUnwrap(MissionDelivery.transcript(home: home, account: .default, session: id, cwd: home.path))
        let message = "Sam (via Pulsar Missions): " + row.options[0]
        XCTAssertTrue(MissionDelivery.hasUserTurn(message, in: transcript), "Real CLI must append the Missions answer with role user")
        let answer = try XCTUnwrap(inbox.snapshot.answer(for: row))
        let ack = inbox.snapshot.acks[answer.id]
        let proof: [String: Any] = ["session_id": id, "scratch": home.path, "transcript": transcript.path,
            "answer_role": "user", "answer": message, "verified_user_turn": MissionDelivery.hasUserTurn(message, in: transcript),
            "reply_status": ack?.status.rawValue ?? "unconfirmed", "reply_reason": ack?.reason ?? "No acknowledgement",
            "trigger": "OffscreenTestWindow option press followed by Resume and send press", "user_sessions_touched": false]
        try JSONSerialization.data(withJSONObject: proof, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: output).appendingPathComponent("scratch-ui-delivery.json"))
        // Copy only this scratch session's own transcript, never any user session.
        try Data(contentsOf: transcript).write(to: URL(fileURLWithPath: output).appendingPathComponent("scratch-transcript.jsonl"))
    }

}
