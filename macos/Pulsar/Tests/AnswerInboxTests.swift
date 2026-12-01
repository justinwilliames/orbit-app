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
        XCTAssertEqual(snapshot.status(for: row, now: now), "Sent · waiting for the session")
        XCTAssertEqual(snapshot.status(for: row, now: now.addingTimeInterval(600)), "Sent · waiting for the session")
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
            XCTAssertNotEqual(InboxSnapshot(asks: [changed]).group(for: changed), .done, "Ask state alone is not a done acknowledgement")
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
    func testResumeOnlyForProvenIdleOrPulsarLaunchedAndNeverLiveDesktop() {
        var row = ask()
        let idle = LiveSession(id: "local-one", cliSessionId: "cli-one", title: "Sample", startedAt: now, lastActivityAt: now.addingTimeInterval(-600))
        var live = idle; live.lastActivityAt = now
        XCTAssertFalse(InboxOutbox.canResume(row, sessions: [], launched: [], now: now))
        XCTAssertTrue(InboxOutbox.canResume(row, sessions: [idle], launched: [], now: now))
        XCTAssertFalse(InboxOutbox.canResume(row, sessions: [live], launched: [], now: now))
        XCTAssertTrue(InboxOutbox.canResume(row, sessions: [], launched: ["cli-one"], now: now))
        row.target.session_local_id = "local-one"
        XCTAssertFalse(InboxOutbox.canResume(row, sessions: [live], launched: ["cli-one"], now: now))
        let argv = InboxOutbox.resumeArguments(cliID: "cli-one", message: "A quoted message; $(nothing)")
        XCTAssertEqual(argv, ["--resume", "cli-one", "-p", "A quoted message; $(nothing)", "--output-format", "stream-json", "--permission-mode", "default"])
        XCTAssertFalse(argv.contains { $0.contains("bypass") || $0.contains("dangerously") })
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
        func run(executable: URL, arguments: [String], cwd: URL?, timeout: TimeInterval, environment: [String: String]) async -> ClaudeCLIOutput {
            calls.append(arguments); environments.append(environment); return ClaudeCLIOutput(status: 0, output: "")
        }
        func start(executable: URL, arguments: [String], cwd: URL, log: URL, environment: [String: String]) async -> ClaudeCLIOutput {
            calls.append(arguments); environments.append(environment); return ClaudeCLIOutput(status: 0, output: "")
        }
    }
    func testInjectedDeliveryLeavesLiveDesktopQueuedAndIdleResumeIsDurable() async throws {
        let home = try home(), row = ask()
        try save([row], at: home)
        let bin = home.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let executable = bin.appendingPathComponent("claude")
        try Data().write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let runner = RecordingCLI()
        let cli = ClaudeCLI(resolver: ClaudeCLIResolver(home: home, path: bin.path), runner: runner)
        let outbox = InboxOutbox(home: home, cli: cli)
        let value = try await outbox.enqueueAnswer(row, kind: .answer, answer: row.options[0], now: now)
        var session = LiveSession(id: "local_desktop", cliSessionId: "cli-one", title: "Sample", startedAt: now, lastActivityAt: now)
        await outbox.deliver(value, ask: row, sessions: [session], now: now)
        var calls = await runner.calls
        XCTAssertTrue(calls.isEmpty, "Live desktop must stay in outbox even when only the CLI ID is supplied")
        session.lastActivityAt = now.addingTimeInterval(-601)
        await outbox.deliver(value, ask: row, sessions: [session], now: now)
        calls = await runner.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(Array(calls[0].suffix(2)), ["--permission-mode", "default"])
        XCTAssertFalse(calls[0].contains { $0.contains("bypass") || $0.contains("dangerously") })
        let restarted = InboxOutbox(home: home, cli: cli)
        await restarted.deliver(value, ask: row, sessions: [session], now: now)
        calls = await runner.calls; XCTAssertEqual(calls.count, 1)
        let snapshot = await restarted.load()
        XCTAssertNil(snapshot.acks[value.id], "Process exit is not a delivery acknowledgement")
    }
    func testStallRecoveryUsesFolderMappingAndKeepsOwningAccountAfterSettingsChange() async throws {
        let home = try home().resolvingSymlinksInPath(), row = ask(), store = ClaudeAccounts(home: home)
        let work = try store.add("Work"), personal = try store.add("Personal")
        try store.select(personal); try store.pinOrchestrator(personal)
        try store.map("~/code/client-project", to: work)
        try save([row], at: home)
        let bin = home.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let executable = bin.appendingPathComponent("claude")
        try Data().write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let runner = RecordingCLI(), cli = ClaudeCLI(resolver: ClaudeCLIResolver(home: home, path: bin.path), runner: runner)
        let outbox = InboxOutbox(home: home, cli: cli)
        let value = try await outbox.enqueueAnswer(row, kind: .answer, answer: row.options[0], now: now)
        var session = LiveSession(id: "local_desktop", cliSessionId: "cli-one", title: "Review folder rules", startedAt: now,
            lastActivityAt: now.addingTimeInterval(-601), cwd: home.appendingPathComponent("code/client-project/src").path)
        await outbox.deliver(value, ask: row, sessions: [session], now: now)
        var environments = await runner.environments
        XCTAssertEqual(environments.first?["CLAUDE_CONFIG_DIR"], work.configDirectory(home: home)?.path)
        // A known account always pins recovery to the session's original config, even after a manual rule change.
        session.account = work.name
        try store.map("~/code/client-project", to: personal)
        let second = ask("ask-two")
        try save([row, second], at: home)
        let secondValue = try await outbox.enqueueAnswer(second, kind: .answer, answer: second.options[0], now: now)
        await outbox.deliver(secondValue, ask: second, sessions: [session], now: now)
        environments = await runner.environments
        XCTAssertEqual(environments.count, 2)
        XCTAssertTrue(environments.allSatisfy { $0["CLAUDE_CONFIG_DIR"] == work.configDirectory(home: home)?.path })
        XCTAssertEqual(try store.orchestrator(), personal)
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

    func testAttentionIncludesEveryActionableCardAndDeduplicatesPermissionWait() {
        let snapshot = InboxSnapshot(asks: [ask()])
        let live = LiveSessionsSnapshot()
        let prompt = PermissionPrompt(id: "permission", session: "permission-session", name: "Sample read",
            tool: "Read", command: "/sample/file", project: "/sample", input: Data(), hosted: true)
        XCTAssertEqual(snapshot.attentionCount(live), 1)
        XCTAssertEqual(snapshot.attentionCount(live, permissions: [prompt]), 2)
        XCTAssertEqual(snapshot.attentionCount(live, recoveryCount: 2), 3, "Spinning and failed recovery both need a decision")
        XCTAssertEqual(snapshot.attentionCount(live, hasProposal: true), 2)
        XCTAssertEqual(snapshot.attentionCount(live, healthCount: 1), 2)
        XCTAssertEqual(snapshot.attentionCount(live, permissions: [prompt], recoveryCount: 2, hasProposal: true, healthCount: 1), 6)
        let waiting = LiveSession(id: "permission-session", title: "Sample read", state: .waiting_on_user, startedAt: now, lastActivityAt: now)
        XCTAssertEqual(InboxSnapshot().attentionCount(LiveSessionsSnapshot(sessions: [waiting]), permissions: [prompt]), 1)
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
            XCTAssertEqual(offset, 0, accuracy: 1, "Permission card must start at its top", file: file, line: line)
        }
        assertAtTop()
        for apply in [{ store.apply(.mapFocus) }, { store.apply(.missionControl) }, { store.applySaved("Review") }, { store.apply(.default) }, { store.apply(.default) }] {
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
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: command ? .command : [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: characters == "\r" ? 36 : 0)!
            window.sendEvent(event)
        }
        for (index, row) in asks.enumerated() {
            switch row.kind {
            case .decision:
                press("1")
                try await SafeSleep.sleep(.milliseconds(60))
                XCTAssertEqual(inbox.snapshot.answers.count, index, "Choosing an answer must not send it")
                press("\r", command: true)
            case .reply:
                press("r")
                try await SafeSleep.sleep(.milliseconds(60))
                press("A sample answer")
                try await SafeSleep.sleep(.milliseconds(60))
                press("\r", command: true)
            case .approve_outward:
                press("\r", command: true)
                try await SafeSleep.sleep(.milliseconds(60))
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
}
