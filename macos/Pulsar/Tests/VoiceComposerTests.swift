import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor
private final class ComposerVoiceRecognition: PushToTalkRecognizing {
    let text: String
    init(_ text: String) { self.text = text }
    func start() async throws {}
    func finish() async throws -> String { text }
    func cancel() {}
}

private struct NativeVoiceComposerFixture: View {
    @ObservedObject var model: NativeChatModel
    var body: some View {
        ChatComposer(text: $model.draft, send: model.sendDraft, interrupt: {}, focused: true,
            focusRequest: model.composerFocusRequest)
    }
}

@MainActor
final class VoiceComposerTests: XCTestCase {
    private let expected = URL(string: "https://claude.ai/code/session_fixture")!
    private let transcript = "Review the sample.\nKeep 'quotes', <markup> and 🌊."

    private func defaults() throws -> UserDefaults {
        let name = "Pulsar.VoiceComposerTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func page(_ shape: String) async throws -> MissionFixturePage {
        _ = NSApplication.shared
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/voice-composer-\(shape)-v2.html")
        let web = try MissionFixturePage(url: url)
        let window = OffscreenTestWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = web.view; window.orderBack(nil)
        addTeardownBlock { @MainActor in
            web.stopLoading(); window.orderOut(nil); window.contentView = nil; window.close()
            VoiceDraftRecovery.shared.draft = nil; VoiceDraftRecovery.shared.insert = {}
        }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if !web.isLoading, (try? await web.evaluateJavaScript("!!window.fixture")) as? Bool == true { break }
            try await SafeSleep.sleep(.milliseconds(25))
        }
        let ready = try await web.evaluateJavaScript("!!window.fixture") as? Bool
        XCTAssertEqual(ready, true)
        XCTAssertEqual(web.url, url)
        XCTAssertFalse(window.isOnAnyScreen)
        return web
    }

    private func model(_ web: MissionFixturePage, url: URL? = nil, coordinator: ComposerCoordinator? = nil,
                       loading: Bool = false) -> ChiefOfStaffWebModel {
        let port = VoiceComposerPage(url: { url ?? self.expected }, isLoading: { loading }, generation: { 1 },
            evaluate: { try await web.evaluateJavaScript($0) }, focus: {})
        return ChiefOfStaffWebModel(voicePage: port, sessionURL: expected, coordinator: coordinator ?? ComposerCoordinator())
    }

    private func value(_ script: String, _ web: MissionFixturePage) async throws -> String? {
        try await web.evaluateJavaScript(script) as? String
    }
    private func assertUnsent(_ web: MissionFixturePage, file: StaticString = #filePath, line: UInt = #line) async throws {
        let clicks = try await web.evaluateJavaScript("fixture.clicks") as? Int
        let enters = try await web.evaluateJavaScript("fixture.enters") as? Int
        XCTAssertEqual(clicks, 0, file: file, line: line); XCTAssertEqual(enters, 0, file: file, line: line)
    }

    func testPushToTalkTranscriptReachesWebComposerWithoutSending() async throws {
        let web = try await page("prosemirror")
        let model = model(web, url: URL(string: "https://claude.ai/chat/fixture?redirect=1"))
        let talk = PushToTalk(recognizer: ComposerVoiceRecognition(transcript), permissions: VoicePermissionFixture(),
            route: { text, reply in await model.stageVoiceText(text, reply: reply) }, enqueue: { _ in XCTFail("No reply before sending") })
        talk.press()
        let started = Date().addingTimeInterval(2)
        while !talk.isListening, Date() < started { try await SafeSleep.sleep(.milliseconds(10)) }
        XCTAssertTrue(talk.isListening)
        talk.release()
        let finished = Date().addingTimeInterval(3)
        while talk.state != .idle, Date() < finished { try await SafeSleep.sleep(.milliseconds(10)) }
        XCTAssertEqual(talk.state, .idle)
        XCTAssertNil(talk.notice); XCTAssertFalse(talk.showsHelp, "Success must leave keyboard focus in the composer")
        XCTAssertTrue(model.pasteNotice?.contains("inserted") == true)
        let text = try await value("document.activeElement.innerText", web)
        XCTAssertEqual(text, transcript); XCTAssertNil(model.pendingVoiceDraft)
        try await assertUnsent(web)
    }

    func testConversationNormalizationAndIdentity() {
        let variants = ["https://CLAUDE.AI:443/code/session_fixture/?source=voice#draft",
                        "https://claude.ai/chat/fixture?redirect=1", "https://claude.ai/chat/session_fixture/"]
        for variant in variants {
            XCTAssertTrue(VoiceConversation.same(expected, URL(string: variant)))
        }
        XCTAssertEqual(VoiceConversation.normalized(URL(string: variants[0])), "https://claude.ai/code/session_fixture")
        for other in ["https://claude.ai/chat/other", "https://claude.ai/code", "https://claude.ai.evil.test/chat/fixture", "http://claude.ai/chat/fixture"] {
            XCTAssertFalse(VoiceConversation.same(expected, URL(string: other)))
        }
    }

    func testExactAndRedirectedConversationInsertBothShapesFocusAndNeverSubmitByDefault() async throws {
        let defaults = try defaults()
        XCTAssertFalse(VoiceChatSettings.hotkeyEnabled(in: defaults))
        for shape in ["prosemirror", "textarea"] {
            for current in [expected, URL(string: "https://claude.ai/chat/fixture/?source=redirect#composer")!,
                            URL(string: "https://claude.ai/chat/other")!, URL(string: "https://claude.ai/new")!] {
                let web = try await page(shape)
                let model = model(web, url: current)
                let notice = await model.stageVoiceText(transcript) { _ in XCTFail("Draft cannot have a reply yet") }
                XCTAssertNil(notice)
                XCTAssertTrue(model.pasteNotice?.contains("inserted") == true)
                XCTAssertNil(model.pendingVoiceDraft)
                let text = try await value("document.activeElement.value ?? document.activeElement.innerText", web)
                XCTAssertEqual(text, transcript)
                let version = try await web.evaluateJavaScript("window.__pulsarVoiceAdapterVersion") as? Int
                XCTAssertEqual(version, 2)
                let inputs = try await web.evaluateJavaScript("fixture.inputs") as? Int
                XCTAssertGreaterThan(inputs ?? 0, 0, "The controlled composer must receive an input event")
                try await assertUnsent(web)
                // Enter is still delivered to the focused composer for the user's next action.
                _ = try await web.evaluateJavaScript("document.activeElement.dispatchEvent(new KeyboardEvent('keydown', {key:'Enter', bubbles:true}))")
                let enters = try await web.evaluateJavaScript("fixture.enters") as? Int
                XCTAssertEqual(enters, 1)
            }
        }
    }

    func testURLDecorationChangeDuringSnapshotStillInsertsInSameConversation() async throws {
        let web = try await page("textarea")
        var current = expected
        let port = VoiceComposerPage(url: { current }, isLoading: { false }, generation: { 1 }, evaluate: { script in
            if script == WebVoiceReply.snapshotScript {
                current = URL(string: "https://claude.ai/chat/fixture/?source=redirect#composer")!
            }
            return try await web.evaluateJavaScript(script)
        }, focus: {})
        let model = ChiefOfStaffWebModel(voicePage: port, sessionURL: expected, coordinator: ComposerCoordinator())
        let result = await model.stageVoiceText(transcript) { _ in }
        XCTAssertNil(result); XCTAssertNil(model.pendingVoiceDraft)
        let text = try await value("document.activeElement.value", web)
        XCTAssertEqual(text, transcript)
        try await assertUnsent(web)
    }

    func testExistingDraftPreservedAndTextareaNativeSetterFallback() async throws {
        for shape in ["prosemirror", "textarea"] {
            let web = try await page(shape)
            _ = try await web.evaluateJavaScript(OrchestratorComposer.voiceInsertion("Existing draft"))
            if shape == "textarea" { _ = try await web.evaluateJavaScript("document.execCommand = () => false") }
            let model = model(web)
            _ = await model.stageVoiceText(transcript) { _ in }
            let text = try await value("document.activeElement.value ?? document.activeElement.innerText", web)
            XCTAssertEqual(text, "Existing draft\n\n" + transcript)
            XCTAssertNil(model.pendingVoiceDraft)
            try await assertUnsent(web)
        }
    }

    func testMissingUnknownAmbiguousAndFutureComposerRetainWithVisibleRecovery() async throws {
        for setup in ["editor.remove()", "editor.className = ''; editor.removeAttribute('contenteditable')",
                      "editor.after(editor.cloneNode(true))", "document.querySelector('meta[name=pulsar-composer-version]').content = '999'"] {
            let web = try await page("prosemirror")
            _ = try await web.evaluateJavaScript(setup)
            let model = model(web)
            let result = await model.stageVoiceText(transcript) { _ in }
            XCTAssertEqual(result, "Voice draft retained"); XCTAssertEqual(model.pasteNotice, result)
            XCTAssertEqual(model.pendingVoiceDraft, transcript)
            XCTAssertEqual(VoiceDraftRecovery.shared.draft, transcript)
            try await assertUnsent(web)
            try await assertToast(model)
        }
    }

    private func assertToast(_ model: ChiefOfStaffWebModel) async throws {
        let host = NSHostingView(rootView: VoiceDraftToast(draft: try XCTUnwrap(model.pendingVoiceDraft)) {}.frame(width: 400))
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        try await SafeSleep.sleep(.milliseconds(50)); host.layoutSubtreeIfNeeded()
        let visible = UISnapshotHarness.visibleText(in: window)
        for text in ["voice draft retained", "insert voice draft", "copy"] { XCTAssertTrue(visible.contains(text), visible) }
        XCTAssertFalse(window.isOnAnyScreen)
    }

    func testBusyCoordinatorRetainsImmediatelyAndExplicitRetryInsertsOnce() async throws {
        let web = try await page("textarea"), coordinator = ComposerCoordinator()
        XCTAssertTrue(coordinator.tryAcquire())
        let model = model(web, coordinator: coordinator)
        let result = await model.stageVoiceText(transcript) { _ in }
        XCTAssertEqual(result, "Voice draft retained"); XCTAssertEqual(model.pendingVoiceDraft, transcript)
        XCTAssertTrue(coordinator.busy, "Failed acquisition must not release another owner")
        _ = await model.stageVoiceText("Second transcript") { _ in }
        XCTAssertEqual(model.pendingVoiceDraft, transcript + "\nSecond transcript")
        try await assertToast(model); try await assertUnsent(web)
        coordinator.release()
        model.insertPendingVoiceDraft()
        let deadline = Date().addingTimeInterval(3)
        while model.pendingVoiceDraft != nil, Date() < deadline { try await SafeSleep.sleep(.milliseconds(25)) }
        XCTAssertNil(model.pendingVoiceDraft)
        let text = try await value("document.querySelector('textarea').value", web)
        XCTAssertEqual(text, transcript + "\nSecond transcript")
        XCTAssertFalse(coordinator.busy)
        try await assertUnsent(web)
    }

    func testUnavailableLoadingSignInAndForeignPagesNeverEvaluateAndRetain() async throws {
        for current in [nil, URL(string: "https://claude.ai/login"), URL(string: "https://example.test/chat/fixture")] as [URL?] {
            let port = VoiceComposerPage(url: { current }, isLoading: { false }, generation: { 0 },
                evaluate: { _ in XCTFail("Ineligible page evaluated"); return nil }, focus: { XCTFail("Ineligible page focused") })
            let model = ChiefOfStaffWebModel(voicePage: port, sessionURL: expected, coordinator: ComposerCoordinator())
            let result = await model.stageVoiceText(transcript) { _ in }
            XCTAssertEqual(result, "Voice draft retained"); XCTAssertEqual(model.pendingVoiceDraft, transcript)
        }
        let web = try await page("textarea")
        let loading = model(web, loading: true)
        let result = await loading.stageVoiceText(transcript) { _ in }
        XCTAssertEqual(result, "Voice draft retained"); try await assertUnsent(web)
    }

    func testConcurrentTranscriptRetainsOnlyUninsertedSuffix() async throws {
        let coordinator = ComposerCoordinator()
        var gate: CheckedContinuation<Any?, Error>?
        let port = VoiceComposerPage(url: { self.expected }, isLoading: { false }, generation: { 1 }, evaluate: { script in
            if script == WebVoiceReply.snapshotScript { return nil }
            return try await withCheckedThrowingContinuation { gate = $0 }
        }, focus: {})
        let model = ChiefOfStaffWebModel(voicePage: port, sessionURL: expected, coordinator: coordinator)
        let first = Task { await model.stageVoiceText(self.transcript) { _ in } }
        let deadline = Date().addingTimeInterval(2)
        while gate == nil, Date() < deadline { try await SafeSleep.sleep(.milliseconds(10)) }
        guard let gate else { first.cancel(); return XCTFail("First insertion never started") }
        let second = await model.stageVoiceText("Second transcript") { _ in }
        XCTAssertEqual(second, "Voice draft retained")
        gate.resume(returning: "inserted")
        _ = await first.value
        XCTAssertEqual(model.pendingVoiceDraft, "Second transcript")
        XCTAssertEqual(model.pasteNotice, "Voice draft retained")
        XCTAssertFalse(coordinator.busy)
    }

    func testEvaluationErrorAndNavigationDuringInsertionRetain() async throws {
        for fail in [true, false] {
            var generation = 0
            let port = VoiceComposerPage(url: { self.expected }, isLoading: { false }, generation: { generation }, evaluate: { script in
                if script == WebVoiceReply.snapshotScript { return nil }
                if fail { throw InboxOutbox.Failure("Fixture JS failure") }
                generation += 1; return "inserted"
            }, focus: {})
            let model = ChiefOfStaffWebModel(voicePage: port, sessionURL: expected, coordinator: ComposerCoordinator())
            let result = await model.stageVoiceText(transcript) { _ in }
            XCTAssertEqual(result, "Voice draft retained"); XCTAssertEqual(model.pendingVoiceDraft, transcript)
        }
    }

    func testLegacyImmediateSettingCannotSubmitVoiceDrafts() async throws {
        let defaults = try defaults()
        defaults.set(true, forKey: "voice.sendImmediately")
        XCTAssertTrue(defaults.bool(forKey: "voice.sendImmediately"))
        for shape in ["prosemirror", "textarea"] {
            let web = try await page(shape), model = model(web)
            let result = await model.stageVoiceText(transcript) { _ in }
            XCTAssertNil(result)
            XCTAssertTrue(model.pasteNotice?.contains("press Enter") == true)
            let clicks = try await web.evaluateJavaScript("fixture.clicks") as? Int
            XCTAssertEqual(clicks, 0)
        }
    }

    func testImmediateSettingKeepsPreexistingDraftForReview() async throws {
        let defaults = try defaults()
        defaults.set(true, forKey: "voice.sendImmediately")
        XCTAssertTrue(defaults.bool(forKey: "voice.sendImmediately"))
        let web = try await page("textarea")
        _ = try await web.evaluateJavaScript(OrchestratorComposer.voiceInsertion("Existing draft"))
        let model = model(web)
        let result = await model.stageVoiceText(transcript) { _ in }
        XCTAssertNil(result)
        XCTAssertTrue(model.pasteNotice?.contains("press Enter") == true)
        try await assertUnsent(web)
    }

    func testHiddenFieldIsIgnoredAndFailedDuplicateInsertionIsRetained() async throws {
        let web = try await page("prosemirror")
        _ = try await web.evaluateJavaScript("const hidden = document.createElement('textarea'); hidden.style.display = 'none'; document.querySelector('main').append(hidden)")
        let model = model(web)
        _ = await model.stageVoiceText(transcript) { _ in }
        XCTAssertNil(model.pendingVoiceDraft)
        _ = try await web.evaluateJavaScript("document.execCommand = () => false")
        let result = await model.stageVoiceText(transcript) { _ in }
        XCTAssertEqual(result, "Voice draft retained")
        XCTAssertEqual(model.pendingVoiceDraft, transcript)
        let text = try await value("document.activeElement.innerText", web)
        XCTAssertEqual(text, transcript)
        try await assertUnsent(web)
    }

    func testNativeVoiceDraftRestoresComposerFocusWithoutSending() async throws {
        _ = NSApplication.shared
        let model = NativeChatModel(resolve: { XCTFail("Staging must not launch CLI"); return nil })
        let host = NSHostingView(rootView: NativeVoiceComposerFixture(model: model))
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        try await SafeSleep.sleep(.milliseconds(80))
        func composer(_ view: NSView) -> ChatComposerTextView? {
            if let view = view as? ChatComposerTextView { return view }
            for child in view.subviews { if let found = composer(child) { return found } }
            return nil
        }
        let input = try XCTUnwrap(composer(host))
        window.makeFirstResponder(nil)
        model.stageVoiceText(transcript) { _ in XCTFail("Draft cannot reply") }
        try await SafeSleep.sleep(.milliseconds(80))
        XCTAssertTrue(window.firstResponder === input)
        XCTAssertEqual(input.string, transcript)
        XCTAssertTrue(model.entries.isEmpty); XCTAssertFalse(model.busy)
        XCTAssertFalse(window.isOnAnyScreen)
    }

    func testNativeRouteAlsoStagesByDefaultAndPreservesDraft() {
        let model = NativeChatModel(resolve: { XCTFail("Default voice draft must not launch CLI"); return nil })
        model.stage("Existing draft")
        model.stageVoiceText(transcript) { _ in XCTFail("Unsent draft has no reply") }
        XCTAssertTrue(model.draft.contains("Existing draft")); XCTAssertTrue(model.draft.contains(transcript))
        XCTAssertTrue(model.entries.isEmpty); XCTAssertFalse(model.busy)
    }
}
