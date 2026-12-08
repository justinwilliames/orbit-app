import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import Pulsar

@MainActor
final class MissionRemoteDeliveryTests: XCTestCase {
    private let payload = "Sam (via Pulsar Missions): Use ocean\nKeep the spacing. 'Quoted' <sample> 🌊"
    private var fixtureURL: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/missions-remote-composer.html") }

    private func page() async throws -> (MissionFixturePage, OffscreenTestWindow) {
        _ = NSApplication.shared
        let web = try MissionFixturePage(url: fixtureURL)
        let window = OffscreenTestWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = web.view; window.orderBack(nil)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if !web.isLoading, (try? await web.evaluateJavaScript("!!window.fixture")) as? Bool == true { break }
            try await SafeSleep.sleep(.milliseconds(50))
        }
        XCTAssertEqual(web.url, fixtureURL)
        XCTAssertFalse(window.isOnAnyScreen)
        return (web, window)
    }
    private func close(_ web: MissionFixturePage, _ window: OffscreenTestWindow) {
        web.stopLoading(); window.orderOut(nil); window.contentView = nil; window.close()
    }
    private func evaluate(_ code: String, in web: MissionFixturePage) async throws -> Any? { try await web.evaluateJavaScript(code) }

    func testInsertSubmitAndExactNewUserTurnConfirmationForBothVersionOneShapes() async throws {
        for rich in [false, true] {
            let (web, window) = try await page(); defer { close(web, window) }
            if rich {
                _ = try await evaluate("document.querySelector('textarea').outerHTML = '<div class=\"ProseMirror\" role=\"textbox\" contenteditable=\"true\"></div>'", in: web)
            }
            let result = await web.deliver(payload, url: fixtureURL, timeout: 2)
            XCTAssertEqual(result, .confirmed)
            let content = try await evaluate("document.querySelector('[data-message-author-role=user]').innerText", in: web) as? String
            XCTAssertEqual(content, payload)
            let clicks = try await evaluate("fixture.clicks", in: web) as? Int
            XCTAssertEqual(clicks, 1)
            let otherClicks = try await evaluate("otherClicks", in: web) as? Int
            XCTAssertEqual(otherClicks, 0)
            let untouched = try await evaluate("document.querySelector('#unrelated').value", in: web) as? String
            XCTAssertEqual(untouched, "Leave this fixture field alone")
            let secondClick = try await evaluate(MissionRemoteComposer.submit(payload, url: fixtureURL), in: web) as? String
            XCTAssertEqual(secondClick, "changed")
        }
    }

    func testUnknownShapeAmbiguousComposerAndOccupiedDraftNeverClickOrChangeFields() async throws {
        for setup in [
            "document.querySelector('textarea').placeholder = 'Unknown'; document.querySelector('textarea').removeAttribute('aria-label')",
            "document.querySelector('form').append(document.createElement('textarea'))",
            "document.querySelector('button').setAttribute('aria-label', 'Unknown action')",
            "document.querySelector('textarea').value = 'Private existing draft'"
        ] {
            let (web, window) = try await page(); defer { close(web, window) }
            _ = try await evaluate(setup, in: web)
            let before = try await evaluate("document.body.innerHTML", in: web) as? String
            let result = await web.deliver(payload, url: fixtureURL, timeout: 0.25)
            guard case .notSent = result else { return XCTFail("Unknown shape/draft submitted: \(result)") }
            let after = try await evaluate("document.body.innerHTML", in: web) as? String
            XCTAssertEqual(before, after)
            let clicks = try await evaluate("fixture.clicks", in: web) as? Int
            XCTAssertEqual(clicks, 0)
        }
    }


    func testAdapterVersionAndComposerIdentityMustStillMatchAtSubmit() async throws {
        for change in ["window.__pulsarMission.version++", "document.querySelector('button').outerHTML = document.querySelector('button').outerHTML"] {
            let (web, window) = try await page(); defer { close(web, window) }
            let inserted = try await evaluate(MissionRemoteComposer.insert(payload, url: fixtureURL), in: web) as? String
            XCTAssertEqual(inserted, "inserted")
            _ = try await evaluate(change, in: web)
            let result = try await evaluate(MissionRemoteComposer.submit(payload, url: fixtureURL), in: web) as? String
            XCTAssertEqual(result, "changed")
            let clicks = try await evaluate("fixture.clicks", in: web) as? Int
            XCTAssertEqual(clicks, 0)
        }
    }

    func testMissingConfirmationAndAssistantEchoNeverMeanSent() async throws {
        for setup in ["fixture.confirm = false", "fixture.wrongRole = true"] {
            let (web, window) = try await page(); defer { close(web, window) }
            _ = try await evaluate(setup, in: web)
            let result = await web.deliver(payload, url: fixtureURL, timeout: 0.3)
            guard case .unconfirmed = result else { return XCTFail("False delivery: \(result)") }
            let clicks = try await evaluate("fixture.clicks", in: web) as? Int
            XCTAssertEqual(clicks, 1)
        }
    }

    func testExistingIdenticalTurnRemountIsNotConfirmation() async throws {
        let (web, window) = try await page(); defer { close(web, window) }
        _ = try await evaluate("document.querySelector('[data-testid=user-message]').textContent = " + OrchestratorComposer.encoded(payload) + "; fixture.confirm = false", in: web)
        let inserted = try await evaluate(MissionRemoteComposer.insert(payload, url: fixtureURL), in: web) as? String
        XCTAssertEqual(inserted, "inserted")
        _ = try await evaluate(MissionRemoteComposer.submit(payload, url: fixtureURL), in: web)
        _ = try await evaluate("const old = document.querySelector('[data-testid=user-message]'); old.replaceWith(old.cloneNode(true))", in: web)
        let confirmed = try await evaluate(MissionRemoteComposer.confirmation(payload, url: fixtureURL), in: web) as? Bool
        XCTAssertEqual(confirmed, false)
    }

    func testNavigationMismatchNeverTouchesComposer() async throws {
        let (web, window) = try await page(); defer { close(web, window) }
        // A local URL mismatch models a redirect without contacting any service.
        let result = await web.deliver(payload, url: fixtureURL.appendingPathComponent("other"), timeout: 0.1)
        guard case .notSent = result else { return XCTFail("Mismatched conversation submitted") }
        let clicks = try await evaluate("fixture.clicks", in: web) as? Int
        XCTAssertEqual(clicks, 0)
    }

    private func inboxFixture() throws -> (URL, InboxAsk, LiveSession) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("mission-remote-" + UUID().uuidString)
        let folder = home.appendingPathComponent(".claude/pulsar")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let now = Date(), stamp = ISO8601DateFormatter().string(from: now)
        let ask = InboxAsk(id: "sample-palette", version: 1, mission: "Sample palette", question: "Which palette should we use?", kind: .decision,
            options: ["Use ocean", "Use forest"], target: .init(session_local_id: "local_sample", cli_session_id: "sample-cli"),
            waiting_on: "user", since: stamp, state: .open, updatedAt: stamp)
        try JSONEncoder().encode(InboxDocument(schema: 2, updatedAt: stamp, asks: [ask])).write(to: folder.appendingPathComponent("asks.json"))
        let row = LiveSession(id: "local_sample", cliSessionId: "sample-cli", title: "Sample design session", state: .waiting_on_user,
            startedAt: now, lastActivityAt: now, remoteControl: true, bridgeSessionId: "session_sample", account: "default")
        return (home, ask, row)
    }
    private func waitForDelivery(_ inbox: AnswerInbox, _ ask: InboxAsk) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            await inbox.refresh()
            if let answer = inbox.snapshot.answer(for: ask), let ack = inbox.snapshot.acks[answer.id],
               ack.status != .unconfirmed || ack.reason?.hasPrefix("Delivery started") == false { return }
            try await SafeSleep.sleep(.milliseconds(50))
        }
        XCTFail("Delivery did not settle")
    }

    func testOnlySendTapCanReachRemoteAndConfirmedFixtureRendersSentOffscreen() async throws {
        let (home, ask, row) = try inboxFixture()
        let (web, pageWindow) = try await page(); defer { close(web, pageWindow) }
        let box = InboxOutbox(home: home)
        // Even approved_by=user-click on disk cannot authorize WebKit. Loading is inert.
        let stored = try await box.enqueueAnswer(ask, kind: .answer, answer: "Use ocean")
        var calls = 0
        let inbox = AnswerInbox(outbox: box, connection: ClaudeConnection(status: ClaudeCLIStatus(loggedIn: true)),
            ownerName: "Sam", sessionSource: { [row] in [row] }, nativeDelivery: { _, _ in false }, remoteDelivery: { authorization in
                calls += 1
                XCTAssertEqual(authorization.url.absoluteString, "https://claude.ai/code/session_sample")
                XCTAssertEqual(authorization.account, .default)
                return await web.deliver(authorization.message, url: self.fixtureURL, timeout: 2)
            })
        await inbox.refresh(); await inbox.refresh()
        try await SafeSleep.sleep(.milliseconds(100))
        XCTAssertEqual(calls, 0)
        XCTAssertNil(inbox.snapshot.acks[stored.id])
        let sent = await inbox.send(ask, kind: .answer, answer: "Use ocean")
        XCTAssertTrue(sent)
        try await waitForDelivery(inbox, ask)
        XCTAssertEqual(inbox.snapshot.outcome(for: ask), .delivered)
        XCTAssertEqual(calls, 1)
        // Repeat taps and restarts cannot replay this answer.
        _ = await inbox.send(ask, kind: .answer, answer: "Use ocean")
        try await SafeSleep.sleep(.milliseconds(100)); XCTAssertEqual(calls, 1)
        let restart = AnswerInbox(outbox: InboxOutbox(home: home), connection: inbox.connection, sessionSource: { [row] in [row] },
            nativeDelivery: { _, _ in false }, remoteDelivery: { _ in XCTFail("Restart authorized input"); return .confirmed })
        await restart.refresh(); XCTAssertEqual(calls, 1)
        try await captureSent(inbox, ask: ask, row: row, home: home)
    }

    func testUnknownRemotePageFallsBackToCopyAndNeverResumesHeadlessly() async throws {
        let (home, ask, row) = try inboxFixture()
        let (web, window) = try await page(); defer { close(web, window) }
        _ = try await evaluate("document.querySelector('main').remove()", in: web)
        let runner = AnswerInboxTests.RecordingCLI()
        let inbox = AnswerInbox(outbox: InboxOutbox(home: home, cli: ClaudeCLI(runner: runner), resumeCheck: { _, _ in XCTFail("Remote route resumed"); return true }),
            connection: ClaudeConnection(status: ClaudeCLIStatus(loggedIn: true)), sessionSource: { [row] in [row] }, nativeDelivery: { _, _ in false },
            remoteDelivery: { authorization in await web.deliver(authorization.message, url: self.fixtureURL, timeout: 0.2) })
        _ = await inbox.send(ask, kind: .answer, answer: "Use ocean")
        try await waitForDelivery(inbox, ask)
        XCTAssertEqual(inbox.snapshot.outcome(for: ask), .undelivered)
        let calls = await runner.calls; XCTAssertTrue(calls.isEmpty)
        let answer = try XCTUnwrap(inbox.snapshot.answer(for: ask))
        XCTAssertEqual(inbox.snapshot.acks[answer.id]?.status, .not_sent)
        XCTAssertTrue(inbox.snapshot.acks[answer.id]?.reason?.contains("Copy answer") == true)
    }

    func testRouteRequiresExplicitRemoteControlValidBridgeAndDesktopOwnership() throws {
        let (_, _, row) = try inboxFixture()
        XCTAssertEqual(MissionDelivery.remoteURL(row)?.lastPathComponent, "session_sample")
        for variant in 0..<4 {
            var changed = row
            switch variant {
            case 0: changed.remoteControl = false
            case 1: changed.bridgeSessionId = nil
            case 2: changed.bridgeSessionId = "../other"
            default: changed.id = "sample-cli"
            }
            XCTAssertNil(MissionDelivery.remoteURL(changed))
        }
    }


    func testDesktopReaderCarriesBridgeWithoutAcceptingAskFieldsAsRouting() async throws {
        let (home, ask, _) = try inboxFixture()
        let folder = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/org")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("local_sample.json")
        var object: [String: Any] = ["sessionId": "local_sample", "title": "Sample design session", "cliSessionId": "sample-cli",
            "remoteControlUserEnabled": true, "bridgeSessionIds": ["session_old", "session_current"],
            "lastActivityAt": Date().timeIntervalSince1970 * 1000]
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        let process = SessionProcess(pid: 123, kind: .claude, sessionID: "sample-cli", headless: false, remoteControl: true)
        let engine = LiveSessions(home: home, processProvider: { [process] })
        await engine.refresh()
        let snapshot = await engine.snapshot()
        let row = try XCTUnwrap(MissionDelivery.target(ask, sessions: snapshot.sessions))
        XCTAssertEqual(row.bridgeSessionId, "session_current")
        XCTAssertEqual(MissionDelivery.remoteURL(row)?.absoluteString, "https://claude.ai/code/session_current")
        object["remoteControlUserEnabled"] = false
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        await engine.refresh()
        let off = await engine.snapshot()
        XCTAssertNil(MissionDelivery.target(ask, sessions: off.sessions).flatMap(MissionDelivery.remoteURL))
        await engine.stop()
    }


    private actor ChangingPreview {
        var reads = 0
        func read(_ preview: InboxAsk.Preview) -> Data {
            reads += 1
            return Data((reads == 1 ? preview.text! : "Changed after enqueue").utf8)
        }
    }
    func testApproveOutwardRehashStillVetoesRemoteDelivery() async throws {
        let (home, decision, row) = try inboxFixture()
        var ask = decision; ask.kind = .approve_outward
        ask.preview = .init(text: "Sample preview", sha256: InboxOutbox.hash("Sample preview"))
        try JSONEncoder().encode(InboxDocument(schema: 2, updatedAt: ask.updatedAt, asks: [ask]))
            .write(to: home.appendingPathComponent(".claude/pulsar/asks.json"))
        let reader = ChangingPreview()
        let box = InboxOutbox(home: home, previewReader: { await reader.read($0) })
        var calls = 0
        let inbox = AnswerInbox(outbox: box, connection: ClaudeConnection(status: ClaudeCLIStatus(loggedIn: true)),
            sessionSource: { [row] in [row] }, nativeDelivery: { _, _ in false }, remoteDelivery: { _ in calls += 1; return .confirmed })
        _ = await inbox.send(ask, kind: .approve, answer: "Use ocean", shownHash: ask.preview?.sha256)
        try await waitForDelivery(inbox, ask)
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(inbox.snapshot.outcome(for: ask), .refused)
    }
    func testNamedAccountDoesNotBorrowSelectedOrDefaultWebStore() async throws {
        let (home, ask, source) = try inboxFixture(), accounts = ClaudeAccounts(home: home)
        let work = try accounts.add("Work"), personal = try accounts.add("Personal")
        try accounts.select(personal)
        var row = source; row.account = work.name
        var deliveredAccount: ClaudeAccount?
        let inbox = AnswerInbox(outbox: InboxOutbox(home: home), connection: ClaudeConnection(status: ClaudeCLIStatus(loggedIn: true)),
            sessionSource: { [row] in [row] }, nativeDelivery: { _, _ in false }, remoteDelivery: { authorization in
                deliveredAccount = authorization.account; return .confirmed
            })
        _ = await inbox.send(ask, kind: .answer, answer: "Use ocean")
        try await waitForDelivery(inbox, ask)
        XCTAssertEqual(deliveredAccount, work)
        XCTAssertNotEqual(ChiefOfStaffWebModel.websiteDataStoreIdentifier(account: work), ChiefOfStaffWebModel.websiteDataStoreIdentifier(account: .default))
        XCTAssertNotEqual(ChiefOfStaffWebModel.websiteDataStoreIdentifier(account: work), ChiefOfStaffWebModel.websiteDataStoreIdentifier(account: personal))
        XCTAssertEqual(ChiefOfStaffWebModel.websiteDataStoreIdentifier(account: .default).uuidString, "4E7A2C1B-93D5-4F60-8B2E-7C1D5A9F3E84")
    }

    private func captureSent(_ inbox: AnswerInbox, ask: InboxAsk, row: LiveSession, home: URL) async throws {
        let desktop = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/org")
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        let record: [String: Any] = ["sessionId": row.id, "cliSessionId": row.cliSessionId!, "title": row.title,
            "remoteControlUserEnabled": true, "bridgeSessionIds": [row.bridgeSessionId!],
            "lastActivityAt": Date().timeIntervalSince1970 * 1000]
        try JSONSerialization.data(withJSONObject: record).write(to: desktop.appendingPathComponent(row.id + ".json"))
        let sessions = LiveSessionStore(snapshot: LiveSessionsSnapshot(sessions: [row]), engine: LiveSessions(home: home))
        defer { sessions.stop() }
        for width: CGFloat in [300, 680] {
            for dark in [false, true] {
                let size = NSSize(width: width, height: 500)
                let window = OffscreenTestWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
                defer { window.orderOut(nil); window.contentView = nil; window.close() }
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let host = NSHostingView(rootView: AnswerInboxView(inbox: inbox, permissions: PermissionCenter(home: home), initialAskID: ask.id,
                    sessionStore: sessions).padding(16).frame(width: width, height: size.height).background(DesignTokens.surface)
                    .environment(\.colorScheme, dark ? .dark : .light))
                window.contentView = host; window.orderBack(nil)
                try await SafeSleep.sleep(.milliseconds(150)); host.layoutSubtreeIfNeeded()
                XCTAssertFalse(window.isOnAnyScreen)
                let text = UISnapshotHarness.visibleText(in: window)
                XCTAssertTrue(text.contains("nothing needs you"), text)
                XCTAssertEqual(inbox.snapshot.attentionCount(sessions.snapshot), 0)
                if let output = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let url = URL(fileURLWithPath: output).appendingPathComponent("missions-remote-sent-\(Int(width))-\(dark ? "dark" : "light").png")
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
                }
            }
        }
    }
}

