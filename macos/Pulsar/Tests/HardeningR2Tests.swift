import AppKit
import JavaScriptCore
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor
final class HardeningR2Tests: XCTestCase {
    private func temporaryJournal() -> AcceptJournal {
        AcceptJournal(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("accept-journal.jsonl"))
    }
    private func action(_ id: String = "request") -> AcceptedAction {
        AcceptedAction(requestID: id, context: SessionContext(id: "session-" + id, title: "Proposal " + id,
            ask: "Review this exact request", suggestedReply: "Implement the exact instruction for " + id))
    }
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("Timed out waiting for state")
    }
    private func entry(_ state: AcceptJournal.State) -> AcceptJournal.Entry {
        AcceptJournal.Entry(id: "operation", requestID: "request", actionHash: action().hash,
            nonce: UUID().uuidString, destination: "https://claude.ai/code/session_fixture",
            payloadDigest: AcceptJournal.digest("fixture"), state: state)
    }
    func testRestartAtEveryTransitionNeverAutomaticallyResends() async throws {
        for state in [AcceptJournal.State.queued, .dispatched, .confirmed, .unknown, .cancelled] {
            let journal = temporaryJournal()
            defer { try? FileManager.default.removeItem(at: journal.url.deletingLastPathComponent()) }
            var saved = entry(.queued)
            try journal.append(saved)
            if state != .queued {
                if state != .cancelled {
                    saved.state = .dispatched
                    try journal.append(saved)
                }
                if state != .dispatched { saved.state = state; try journal.append(saved) }
            }
            var sends = 0
            let restored = OrchestratorSender(journal: journal, delay: { _ in }, deliver: { _, _ in sends += 1; return true })
            let expected: AcceptJournal.State = state == .dispatched ? .unknown : state == .queued ? .cancelled : state
            XCTAssertEqual(try journal.read().first?.state, expected)
            for _ in 0..<10 { await Task.yield() }
            XCTAssertEqual(sends, 0)
            if expected == .unknown || expected == .confirmed {
                restored.accept(action())
                XCTAssertFalse(restored.canAccept("request"))
                XCTAssertEqual(sends, 0)
            }
            if expected == .unknown {
                XCTAssertEqual(restored.phases["request"]?.notice, "Couldn't confirm — check the Orchestrator")
            }
        }
    }
    func testOneSendPerExplicitClickWithIntentDurableBeforeTransport() async throws {
        let journal = temporaryJournal()
        defer { try? FileManager.default.removeItem(at: journal.url.deletingLastPathComponent()) }
        var sends = 0
        let accepted = action()
        let sender = OrchestratorSender(journal: journal, delay: { _ in }, deliver: { context, nonce in
            let saved = try! journal.read().first!
            XCTAssertEqual(saved.state, .dispatched)
            XCTAssertEqual(saved.requestID, accepted.requestID)
            XCTAssertEqual(saved.actionHash, accepted.hash)
            XCTAssertEqual(saved.nonce, nonce)
            XCTAssertEqual(nonce.count, 36)
            XCTAssertEqual(saved.payloadDigest, AcceptJournal.digest(OrchestratorSender.acceptedText(context, nonce: nonce)))
            sends += 1
            return true
        })
        XCTAssertEqual(sends, 0)
        for _ in 0..<10 { sender.accept(accepted) }
        try await waitUntil { sender.phases[accepted.requestID] == .sent }
        sender.accept(accepted)
        let restored = OrchestratorSender(journal: journal, delay: { _ in }, deliver: { _, _ in sends += 1; return true })
        restored.accept(accepted)
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(try journal.read().map(\.state), [.confirmed])
    }
    func testUnknownDeliverySurvivesRestartAndRefusesAnotherClick() async throws {
        let journal = temporaryJournal()
        defer { try? FileManager.default.removeItem(at: journal.url.deletingLastPathComponent()) }
        var sends = 0
        let sender = OrchestratorSender(journal: journal, delay: { _ in }, deliver: { _, _ in sends += 1; return false })
        sender.accept(action())
        try await waitUntil { sender.phases["request"] == .unconfirmed }
        let restored = OrchestratorSender(journal: journal, delay: { _ in }, deliver: { _, _ in sends += 1; return true })
        restored.accept(action())
        XCTAssertEqual(restored.phases["request"], .unconfirmed)
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(sender.activity.entries.last?.outcome, OrchestratorSender.Phase.unconfirmed.notice)
        XCTAssertNotNil(sender.activity.retry[sender.activity.entries.last!.id])
    }
    func testJournalCorruptionAndQueuedWriteFailureFailClosed() throws {
        let journal = temporaryJournal()
        defer { try? FileManager.default.removeItem(at: journal.url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: journal.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{partial".utf8).write(to: journal.url)
        var sends = 0
        let sender = OrchestratorSender(journal: journal, delay: { _ in }, deliver: { _, _ in sends += 1; return true })
        sender.accept(action())
        XCTAssertNotNil(sender.journalError)
        XCTAssertFalse(sender.canAccept("request"))
        XCTAssertEqual(sends, 0)
        try FileManager.default.removeItem(at: journal.url)
        sender.restore()
        try FileManager.default.createDirectory(at: journal.url, withIntermediateDirectories: true)
        sender.accept(action())
        XCTAssertEqual(sender.phases["request"], .persistenceFailed)
        XCTAssertEqual(sends, 0)
    }
    func testDispatchIntentWriteFailurePreventsTransport() async throws {
        let journal = temporaryJournal()
        defer { try? FileManager.default.removeItem(at: journal.url.deletingLastPathComponent()) }
        var sends = 0
        let sender = OrchestratorSender(journal: journal, delay: { _ in
            try FileManager.default.removeItem(at: journal.url)
            try FileManager.default.createDirectory(at: journal.url, withIntermediateDirectories: true)
        }, deliver: { _, _ in sends += 1; return true })
        sender.accept(action())
        try await waitUntil { sender.journalError != nil }
        XCTAssertEqual(sends, 0)
        XCTAssertFalse(sender.canAccept("request"))
    }
    func testFailureSavingConfirmationLeavesDurableUnknownOnRestart() async throws {
        let journal = temporaryJournal()
        defer { try? FileManager.default.removeItem(at: journal.url.deletingLastPathComponent()) }
        let backup = journal.url.appendingPathExtension("backup")
        let sender = OrchestratorSender(journal: journal, delay: { _ in }, deliver: { _, _ in
            try! FileManager.default.moveItem(at: journal.url, to: backup)
            try! FileManager.default.createDirectory(at: journal.url, withIntermediateDirectories: true)
            return true
        })
        sender.accept(action())
        try await waitUntil { sender.phases["request"] == .unconfirmed }
        try FileManager.default.removeItem(at: journal.url)
        try FileManager.default.moveItem(at: backup, to: journal.url)
        var sends = 0
        let restored = OrchestratorSender(journal: journal, delay: { _ in }, deliver: { _, _ in sends += 1; return true })
        restored.accept(action())
        XCTAssertEqual(restored.phases["request"], .unconfirmed)
        XCTAssertEqual(try journal.read().first?.state, .unknown)
        XCTAssertEqual(sends, 0)
    }
    func testConfirmedAcceptWaitsBehindAnotherSendAndCannotDuplicate() async throws {
        let journal = temporaryJournal()
        defer { try? FileManager.default.removeItem(at: journal.url.deletingLastPathComponent()) }
        var release: CheckedContinuation<Void, Never>?
        var sends = 0
        let sender = OrchestratorSender(journal: journal, deliver: { _, _ in
            sends += 1
            if sends == 1 { await withCheckedContinuation { release = $0 } }
            return true
        })
        sender.accept(action("first"))
        try await waitUntil { release != nil }
        sender.accept(action("second"))
        sender.accept(action("second"))
        XCTAssertEqual(sender.phases["second"], .sending)
        release?.resume()
        try await waitUntil { sender.phases["second"] == .sent }
        XCTAssertEqual(sends, 2)
        XCTAssertEqual(try journal.read().first { $0.requestID == "second" }?.state, .confirmed)
    }
    func testDispatchBoundaryFailureAndPageFailureHaveDistinctOutcomes() async {
        enum Failure: Error { case fixture }
        var dispatches = 0
        let rejected = await OrchestratorSender.performSubmission(action().context, nonce: "fixture", evaluate: { script in
            if script.contains("execCommand('insertText'") { return "inserted" }
            if script.contains("execCommand('delete'") { return true }
            dispatches += 1; return true
        }, beforeDispatch: { throw Failure.fixture })
        XCTAssertEqual(rejected, .notAttempted)
        XCTAssertEqual(dispatches, 0)
        let unknown = await OrchestratorSender.performSubmission(action().context, nonce: "fixture", evaluate: { script in
            if script.contains("execCommand('insertText'") { return "inserted" }
            if script.contains("execCommand('delete'") { return true }
            dispatches += 1; throw Failure.fixture
        }, beforeDispatch: {})
        XCTAssertEqual(unknown, .unknown)
        XCTAssertEqual(dispatches, 1)
    }
    func testAllFlatRequestsReachWaitingOrGoneQuietBeforeAnyLimitOrFold() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/org")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let now = Date().timeIntervalSince1970 * 1000
        for index in 0..<36 {
            let record: [String: Any] = ["sessionId": "local_\(index)", "title": "Routine \(index)",
                "scheduledTaskId": "shared-routine", "lastActivityAt": now - Double(index) * 86_400_000,
                "postTurnSummary": ["needs_action": "Question \(index)", "status_category": index % 2 == 0 ? "blocked" : "waiting"],
                "backgroundTaskSuggestions": [["id": "proposal", "title": "Proposal", "prompt": "Exact instruction \(index)", "createdAt": now - Double(index) * 86_400_000]]]
            try JSONSerialization.data(withJSONObject: record).write(to: directory.appendingPathComponent("local_\(index).json"))
        }
        let snapshot = AgentMapReader(home: root).build()
        XCTAssertNil(snapshot.error)
        XCTAssertEqual(snapshot.workloadNodes.count, 36)
        XCTAssertEqual(snapshot.requests.count, 72)
        XCTAssertEqual(Set(snapshot.requests.map(\.id)).count, 72)
        let columns = ProgramsBoard.columns(snapshot: snapshot, tucked: { _ in true })
        let waiting = columns[WorkloadColumn.allCases.firstIndex(of: .waiting)!]
        let quiet = columns[WorkloadColumn.allCases.firstIndex(of: .quiet)!]
        XCTAssertEqual(Set((waiting + quiet).flatMap(\.allRequests).map(\.id)), Set(snapshot.requests.map(\.id)))
        XCTAssertEqual(waiting.count, 1)
        XCTAssertTrue(quiet.isEmpty)
        XCTAssertEqual(waiting.first?.node.runCount, 36)
        XCTAssertEqual(waiting.first?.node.olderRuns.count, 35)
        for card in (waiting + quiet).flatMap(\.requestItems) {
            if card.need?.kind == .proposal { XCTAssertNotNil(card.action) }
            else { XCTAssertNil(card.action) }
        }
    }
    func testQuestionsReviewsAndTitleOnlyProposalsCannotAuthorizeActions() {
        let now = Date().timeIntervalSince1970 * 1000
        var node = AgentNode(id: "session", title: "Session", depth: 0, role: .program, region: nil, state: .waiting,
            detail: "Question", openPRs: 0, proposals: [Proposal(id: "proposal", title: "Title alone", createdAt: now)], lastActivityAt: now, children: [])
        for kind in [NeedsItem.Kind.question, .reviewReady, .pr, .blocked, .proposal] {
            let need = NeedsItem(id: kind == .proposal ? "session:proposal:proposal" : "session:ask", kind: kind, session: node, text: "Request", since: now)
            XCTAssertNil(WorkloadCardItem(node: node, need: need).action)
        }
        node.proposals[0].instruction = "Full instruction"
        let request = NeedsItem(id: "session:proposal:proposal", kind: .proposal, session: node, text: "Request", since: now)
        let item = WorkloadCardItem(node: node, need: request)
        XCTAssertEqual(item.action?.requestID, request.id)
        XCTAssertEqual(item.action?.context.suggestedReply, "Full instruction")
        XCTAssertNil(WorkloadCardItem(node: node, section: "Other sessions").namedSection)
    }
    func testRoutineBackgroundRunsFoldWithoutLosingRequests() {
        let now = Date().timeIntervalSince1970 * 1000
        let nodes = (0..<4).map { index in
            AgentNode(id: "routine-\(index)", title: "Routine", depth: 0, role: .program, region: nil,
                state: .running, detail: "", statusDetail: "Doing work", openPRs: 0,
                lastActivityAt: now - Double(index), scheduledTaskId: "routine", children: [])
        }
        let columns = ProgramsBoard.columns(snapshot: AgentMapSnapshot(workloadNodes: nodes), tucked: { _ in false })
        let cards = columns.flatMap { $0 }
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards.first?.node.runCount, 4)
        XCTAssertEqual(cards.first?.summary, "Doing work")
    }
    func testCommandCentreGeometryHasGlobalBudgetsAtEveryWindowSize() {
        let targets = (0..<100).map { SessionSource(id: "session-\($0)", title: "A long two-line session label") }
        let hops = targets.flatMap { source in (0..<20).map { RoutingHop(id: source.id + "-\($0)", timestamp: Date(), kind: .incoming, partyID: source.id, summary: "") } }
        for width: CGFloat in [640, 960, 1100, 1280] {
            let geometry = CommandCentreGeometry(size: CGSize(width: width, height: 600), targets: targets, hops: hops)
            XCTAssertEqual(geometry.centre.x, width / 2)
            XCTAssertLessThanOrEqual(geometry.points.count, 12)
            XCTAssertLessThanOrEqual(geometry.packets.count, 24)
            for point in geometry.points {
                XCTAssertGreaterThanOrEqual(point.x - geometry.cardWidth / 2, 20)
                XCTAssertLessThanOrEqual(point.x + geometry.cardWidth / 2, width - 20)
            }
        }
    }
}

extension HardeningR2Tests {
    private func pageFixture() throws -> JSContext {
        let page = try XCTUnwrap(JSContext())
        page.evaluateScript("""
            var window = { sends: 0 };
            var messages = [];
            var button = { disabled: true, getAttribute: () => null, click: () => {
                window.sends++;
                messages.push({ innerText: editor.value, isContentEditable: false, closest: () => null });
                editor.value = '';
            }};
            var form = { querySelector: () => button, querySelectorAll: selector => selector === 'form' ? [] : [editor] };
            function makeEditor() {
                return { value: '', tagName: 'TEXTAREA', disabled: false, readOnly: false,
                    isContentEditable: false, innerText: '',
                    getClientRects: () => [1], closest: selector => selector === 'form' ? form : null,
                    matches: () => false,
                    focus: function() { document.activeElement = this; },
                    setSelectionRange: () => {},
                    dispatchEvent: event => { if(event.type === 'input') button.disabled = false; }
                };
            }
            var editor = makeEditor();
            var document = {
                activeElement: null,
                querySelector: selector => selector === 'main' ? form : null,
                querySelectorAll: selector => selector.startsWith('[contenteditable=') ? [editor] : messages,
                execCommand: (command, unused, text) => { editor.value = command === 'delete' ? '' : text; return true; }
            };
            form.querySelectorAll = selector => selector === 'form' ? [form] : selector.startsWith('[contenteditable=') ? [editor] : messages;
            function KeyboardEvent(type, properties) { this.type = type; Object.assign(this, properties); }
            function InputEvent(type, properties) { this.type = type; Object.assign(this, properties); }

            """)
        XCTAssertNil(page.exception)
        return page
    }
    private func evaluate(_ script: String, in page: JSContext) throws -> Any {
        let value = page.evaluateScript(script)
        if let exception = page.exception {
            XCTFail(exception.toString() ?? "JavaScript error")
            page.exception = nil
            throw CocoaError(.coderInvalidValue)
        }
        guard let value else { return NSNull() }
        if value.isBoolean { return value.toBool() }
        if value.isString { return value.toString() ?? "" }
        return value.toObject() ?? NSNull()
    }
    func testActualJavaScriptChatDoesNotSendAndAcceptSendsExactPayloadOnce() async throws {
        let page = try pageFixture()
        let context = action().context
        XCTAssertEqual(try evaluate(OrchestratorComposer.insertion(context.block()), in: page) as? String, "inserted")
        XCTAssertEqual(page.evaluateScript("window.sends")?.toInt32(), 0)
        let occupied = await OrchestratorSender.performSubmission(context, nonce: "fixture", evaluate: { try self.evaluate($0, in: page) }, beforeDispatch: { XCTFail("Occupied editor must not reach intent boundary") })
        XCTAssertEqual(occupied, .notAttempted)
        page.evaluateScript("editor.value = ''")
        var intents = 0
        let sent = await OrchestratorSender.performSubmission(context, nonce: "fixture", evaluate: { try self.evaluate($0, in: page) }, beforeDispatch: { intents += 1 })
        XCTAssertEqual(sent, .confirmed)
        XCTAssertEqual(intents, 1)
        XCTAssertEqual(page.evaluateScript("window.sends")?.toInt32(), 1)
        XCTAssertEqual(page.evaluateScript("messages[0].innerText")?.toString(), OrchestratorSender.acceptedText(context, nonce: "fixture"))
    }
    func testActualJavaScriptRejectsUserEditsEditorReplacementAndReload() async throws {
        for mutation in ["editor.value += ' my private draft'", "editor = makeEditor()", "window.__pulsarEditor = undefined"] {
            let page = try pageFixture()
            let result = await OrchestratorSender.performSubmission(action().context, nonce: "fixture", evaluate: { script in
                if script.contains("new KeyboardEvent") { page.evaluateScript(mutation) }
                return try self.evaluate(script, in: page)
            }, beforeDispatch: {})
            XCTAssertEqual(result, .notAttempted)
            XCTAssertEqual(page.evaluateScript("window.sends")?.toInt32(), 0)
        }
    }
    func testActualJavaScriptConfirmationRequiresNewFullUserMessage() throws {
        let page = try pageFixture()
        let payload = OrchestratorSender.acceptedText(action().context, nonce: "fixture")
        _ = try evaluate(OrchestratorComposer.insertion(payload, requiresEmpty: true), in: page)
        page.evaluateScript("messages.push({ innerText: 'Only a marker [pulsar:fixture]', isContentEditable: false, closest: () => null })")
        XCTAssertEqual(try evaluate(OrchestratorComposer.confirmation(payload), in: page) as? Bool, false)
        page.evaluateScript("editor.value = ''; messages.push({ innerText: \(OrchestratorComposer.encoded(payload)), isContentEditable: false, closest: () => null })")
        XCTAssertEqual(try evaluate(OrchestratorComposer.confirmation(payload), in: page) as? Bool, true)
        page.evaluateScript("window.__pulsarMessages = new Set(messages)")
        XCTAssertEqual(try evaluate(OrchestratorComposer.confirmation(payload), in: page) as? Bool, false)
    }
    func testRefreshFailureKeepsLastGoodRequestsAndSelection() {
        let store = AgentMapStore()
        let now = Date().timeIntervalSince1970 * 1000
        let node = AgentNode(id: "session", title: "Known request", depth: 0, role: .program, region: nil,
            state: .waiting, detail: "Choose approach", openPRs: 0, lastActivityAt: now, children: [])
        let known = AgentMapSnapshot(workloadNodes: [node])
        store.apply(known)
        let date = store.snapshot.refreshedAt
        let model = WorkloadPresentation()
        let cards = ProgramsBoard.columns(snapshot: store.snapshot, tucked: { _ in false })
        model.open(cards[0][0], in: cards[0])
        store.apply(AgentMapSnapshot(error: "Source unavailable"))
        model.refresh(ProgramsBoard.columns(snapshot: store.snapshot, tucked: { _ in false }))
        XCTAssertEqual(store.snapshot.requestNodes, [node])
        XCTAssertEqual(store.snapshot.requests.count, 1)
        XCTAssertEqual(store.snapshot.staleReason, "Source unavailable")
        XCTAssertEqual(store.snapshot.refreshedAt, date)
        XCTAssertEqual(model.selection?.node.id, node.id)
        store.apply(known)
        XCTAssertNil(store.snapshot.staleReason)
    }
    func testResolvedContrastOnCardChipAndSelectionSurfaces() {
        func color(_ token: Color, appearance: NSAppearance) -> NSColor {
            var result = NSColor.black
            appearance.performAsCurrentDrawingAppearance { result = NSColor(token).usingColorSpace(.sRGB)! }
            return result
        }
        func blend(_ foreground: NSColor, over background: NSColor) -> NSColor {
            let a = foreground.alphaComponent
            return NSColor(srgbRed: foreground.redComponent * a + background.redComponent * (1-a),
                green: foreground.greenComponent * a + background.greenComponent * (1-a),
                blue: foreground.blueComponent * a + background.blueComponent * (1-a), alpha: 1)
        }
        func luminance(_ color: NSColor) -> CGFloat {
            func linear(_ value: CGFloat) -> CGFloat { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
            return linear(color.redComponent) * 0.2126 + linear(color.greenComponent) * 0.7152 + linear(color.blueComponent) * 0.0722
        }
        for name in [NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua] {
            let appearance = NSAppearance(named: name)!
            let surface = color(DesignTokens.surface, appearance: appearance)
            let backgrounds = [DesignTokens.cardSurface, DesignTokens.fill, DesignTokens.accentTint, DesignTokens.raised].map { blend(color($0, appearance: appearance), over: surface) }
            for token in [DesignTokens.text, DesignTokens.textSecondary, DesignTokens.textTertiary, DesignTokens.accentText] {
                for background in backgrounds {
                    let foreground = blend(color(token, appearance: appearance), over: background)
                    let a = luminance(foreground), b = luminance(background)
                    XCTAssertGreaterThanOrEqual((max(a,b)+0.05)/(min(a,b)+0.05), 4.5, "\(name) on \(background)")
                }
            }
        }
    }
}

extension HardeningR2Tests {
    func testLongSpeechKeepsAgentBarWidth() async throws {
        let model = DashboardViewModel()
        let suite = "AgentBarTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let category = DroneRegistry.drones.first { $0.category != "pulsar" }!.category
        for _ in 0..<4 {
            let event = try JSONSerialization.data(withJSONObject: ["id": UUID().uuidString, "type": "speak",
                "agent": category, "text": "Reviewing the changes and checking the project tests.", "duration": 5])
            model.playback.updateFromVoiceActive(try JSONDecoder().decode(VoiceActiveEvent.self, from: event))
        }
        model.playback.elapsed = 5
        let parent = UUID().uuidString
        let rows = [LiveSession(id: parent, title: "🛠 Build project", state: .tool, tool: "Bash", status: "Checking project tests",
                                startedAt: Date(), lastActivityAt: Date(), live: true),
                    LiveSession(id: parent + "/agent-" + UUID().uuidString, parentId: parent, title: "Review changes", droneCategory: category,
                                state: .waiting_on_user, status: "Ready for review", startedAt: Date(), lastActivityAt: Date(), live: true)]
        let sessions = LiveSessionStore(snapshot: LiveSessionsSnapshot(sessions: rows))
        for width in [260.0, 420.0] {
            for expanded in [true, false] {
                for speaking in [false, true] {
                    defaults.set(width, forKey: "agentBar.width")
                    defaults.set(expanded, forKey: "agentBar.expanded")
                    model.playback.isPlaying = speaking
                    let view = AgentBar(viewModel: model, sessions: sessions).frame(height: 720)
                        .defaultAppStorage(defaults).environment(\.colorScheme, .dark)
                    let renderer = ImageRenderer(content: view)
                    let image = try XCTUnwrap(renderer.nsImage)
                    XCTAssertEqual(image.size.width, expanded ? width + 4 : 44)
                    if let directory = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                        // Native hosting captures platform scroll views omitted by ImageRenderer.
                        let host = NSHostingView(rootView: view)
                        let window = NSWindow(contentRect: NSRect(origin: .zero, size: image.size), styleMask: [.borderless], backing: .buffered, defer: false)
                        window.contentView = host
                        host.frame = NSRect(origin: .zero, size: image.size)
                        host.layoutSubtreeIfNeeded()
                        try await Task.sleep(nanoseconds: 50_000_000)
                        host.layoutSubtreeIfNeeded()
                        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        window.orderOut(nil)
                        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory)
                            .appendingPathComponent("agent-bar-\(Int(width))-\(expanded ? "expanded" : "rail")-\(speaking ? "speaking" : "idle").png"))
                    }
                }
            }
        }
    }
    func testCommandCentreRendersCompactAndNormalWidthsInBothAppearances() throws {
        let targets = (0..<12).map { SessionSource(id: "fixture-\($0)", title: "Session \($0) with a two-line descriptive title", isRunning: true, status: "Running") }
        let snapshot = RoutingFlowSnapshot(sources: Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0) }))
        for width: CGFloat in [640, 960, 1100, 1280] {
            for scheme in [ColorScheme.light, .dark] {
                let view = CommandCentreConstellation(snapshot: snapshot, metadata: AgentMapSnapshot(), visible: false, open: { _ in })
                    .frame(width: width, height: 600).environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 1
                let image = try XCTUnwrap(renderer.nsImage)
                XCTAssertEqual(image.size, CGSize(width: width, height: 600))
                if let directory = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
                    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("command-centre-\(Int(width))-\(scheme == .dark ? "dark" : "light").png"))
                }
            }
        }
    }
}

extension HardeningR2Tests {
    func testTwoStaleSendersCannotQueueTheSameActionTwice() async throws {
        let journal = temporaryJournal()
        defer { try? FileManager.default.removeItem(at: journal.url.deletingLastPathComponent()) }
        var sends = 0
        let first = OrchestratorSender(journal: journal, delay: { _ in }, deliver: { _, _ in sends += 1; return true })
        let stale = OrchestratorSender(journal: journal, delay: { _ in }, deliver: { _, _ in sends += 1; return true })
        first.accept(action())
        stale.accept(action())
        try await waitUntil { first.phases["request"] == .sent }
        XCTAssertEqual(sends, 1)
        XCTAssertNotNil(stale.journalError)
        XCTAssertFalse(stale.canAccept("request"))
    }
    func testEveryRequestKindIsLosslessAndUsesItsOwnAge() {
        let now = Date().timeIntervalSince1970 * 1000
        var review = AgentNode(id: "review", title: "Review", depth: 0, role: .program, region: nil,
            state: .waiting, detail: "Review this", openPRs: 0, lastActivityAt: now, children: [])
        review.reviewReady = true
        let done = AgentNode(id: "done", title: "Done", depth: 0, role: .program, region: nil,
            state: .done, detail: "", openPRs: 1, prs: [PR(number: 42, url: "https://example.com/pr/42", state: "OPEN")],
            proposals: [Proposal(id: "old", title: "Old unresolved proposal", createdAt: now - 9 * 86_400_000, instruction: "Exact old action")],
            lastActivityAt: now, children: [])
        let snapshot = AgentMapSnapshot(workloadNodes: [review, done])
        XCTAssertEqual(Set(snapshot.needs.map(\.kind)), [.reviewReady, .pr])
        XCTAssertEqual(snapshot.quietNeeds.map(\.kind), [.proposal])
        let columns = ProgramsBoard.columns(snapshot: snapshot, tucked: { _ in true })
        XCTAssertEqual(Set(columns.flatMap { $0 }.flatMap(\.allRequests).map(\.id)), Set(snapshot.requests.map(\.id)))
        XCTAssertEqual(snapshot.needsRequestCount, 2)
    }
}

extension HardeningR2Tests {
    func testPresentationRootCapCannotLimitUngroupedRequests() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/org")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for index in 0..<28 {
            let record: [String: Any] = ["sessionId": "local_root\(index)", "title": "Root \(index)",
                "lastActivityAt": Date().timeIntervalSince1970 * 1000,
                "postTurnSummary": ["needs_action": "Choose for root \(index)"]]
            try JSONSerialization.data(withJSONObject: record).write(to: directory.appendingPathComponent("local_root\(index).json"))
        }
        let snapshot = AgentMapReader(home: home).build()
        XCTAssertEqual(snapshot.sections.flatMap(\.roots).count, 20)
        XCTAssertEqual(snapshot.requests.count, 28)
        let waiting = ProgramsBoard.columns(snapshot: snapshot, tucked: { _ in false })[0]
        XCTAssertEqual(Set(waiting.flatMap(\.allRequests).map(\.id)), Set(snapshot.requests.map(\.id)))
    }
    func testRestartCancellationInvalidatesAnOlderProcessQueuedTask() async throws {
        let journal = temporaryJournal()
        defer { try? FileManager.default.removeItem(at: journal.url.deletingLastPathComponent()) }
        var release: CheckedContinuation<Void, Never>?
        var sends = 0
        let old = OrchestratorSender(journal: journal, delay: { _ in await withCheckedContinuation { release = $0 } }, deliver: { _, _ in sends += 1; return true })
        old.accept(action())
        try await waitUntil { release != nil }
        let restarted = OrchestratorSender(journal: journal, delay: { _ in }, deliver: { _, _ in sends += 1; return true })
        restarted.accept(action())
        release?.resume()
        try await waitUntil { restarted.phases["request"] == .sent }
        XCTAssertEqual(sends, 1)
    }
}

extension HardeningR2Tests {
    func testRealScriptsWaitForEnabledButtonRetryOnceAndAlwaysCleanFailures() async throws {
        for kind in ["accept", "remove"] {
            for mode in ["delayed", "retry", "retained", "disabled", "no-readback"] {
                let page = try pageFixture()
                page.evaluateScript("""
                    window.clicks = 0;
                    const originalClick = button.click;
                    button.click = () => {
                        window.clicks++;
                        if ('\(mode)' === 'retained' || ('\(mode)' === 'retry' && window.clicks === 1)) return;
                        if ('\(mode)' === 'no-readback') { editor.value = ''; return; }
                        originalClick();
                    };
                    if ('\(mode)' === 'delayed' || '\(mode)' === 'disabled') editor.dispatchEvent = () => {};
                    """)
                var clock = Date(timeIntervalSince1970: 0)
                var intents = 0
                let text = "Fixture (via: one-click \(kind)) [pulsar:fixture]"
                let result = await OrchestratorSender.performSubmission(text: text, kind: kind,
                    evaluate: { try self.evaluate($0, in: page) }, beforeDispatch: { intents += 1 },
                    pause: {
                        clock += 0.25
                        if mode == "delayed", clock.timeIntervalSince1970 >= 0.5 { page.evaluateScript("button.disabled = false") }
                    }, now: { clock })
                XCTAssertEqual(result, ["delayed", "retry"].contains(mode) ? .confirmed : mode == "disabled" ? .notAttempted : .unknown, "\(kind) \(mode)")
                XCTAssertEqual(page.evaluateScript("editor.value")?.toString(), "", "\(kind) \(mode)")
                XCTAssertEqual(page.evaluateScript("window.clicks")?.toInt32(), mode == "disabled" ? 0 : ["retry", "retained"].contains(mode) ? 2 : 1)
                XCTAssertEqual(page.evaluateScript("window.sends")?.toInt32(), ["delayed", "retry"].contains(mode) ? 1 : 0)
                XCTAssertEqual(intents, 1)
            }
        }
    }

    func testRemoveScriptFailureClearsComposerAndAppendsFallback() async throws {
        let page = try pageFixture()
        page.evaluateScript("button.click = () => {}")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = root.appendingPathComponent("mark-done-queue.json")
        let activity = ActionActivity(url: root.appendingPathComponent("activity.json"))
        var calls = 0
        let store = AgentMapStore(clearedURL: root.appendingPathComponent("cleared.json"), markDoneURL: queue,
            removalDelay: { _ in }, removalDeliver: { requests in
                calls += 1
                var clock = Date(timeIntervalSince1970: 0)
                return await OrchestratorSender.performSubmission(text: OrchestratorSender.removedText(requests, nonce: "fixture"), kind: "remove",
                    evaluate: { try self.evaluate($0, in: page) }, beforeDispatch: {}, pause: { clock += 0.25 }, now: { clock })
            }, activity: activity)
        let node = AgentNode(id: "local_fixture", title: "Fixture", depth: 0, role: .program, region: nil,
            state: .idle, detail: "", openPRs: 0, lastActivityAt: 100, children: [])
        store.apply(AgentMapSnapshot(workloadNodes: [node], tuckSessions: [.init(id: node.id, state: .idle, activity: 100)]))
        store.remove(node.id)
        try await waitUntil { activity.entries.last?.outcome == "Removed locally · queued for Orchestrator" }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(page.evaluateScript("editor.value")?.toString(), "")
        XCTAssertEqual(try JSONDecoder().decode([MarkDoneQueue.Request].self, from: Data(contentsOf: queue)).map(\.sessionId), [node.id])
    }
}
