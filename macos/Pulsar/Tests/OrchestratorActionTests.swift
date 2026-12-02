import AppKit
import JavaScriptCore
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor
final class OrchestratorActionTests: XCTestCase {
    func testEveryDefaultSessionActionRoutesToOrchestrator() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let surfaces = ["CommandCentre/AnswerInboxView.swift", "CommandCentre/PermissionCards.swift",
            "CommandCentre/WorkloadBoard.swift", "CommandCentre/LiveMapView.swift", "CommandCentre/AgentBar.swift",
            "CommandCentre/SessionSourceChip.swift", "CommandCentre/CommandCentreView.swift",
            "CommandCentre/CommandCentreConstellation.swift", "CommandCentre/RoutingFlowView.swift", "SystemHealth/SystemHealthView.swift"]
        for surface in surfaces {
            let text = try String(contentsOf: sources.appendingPathComponent(surface), encoding: .utf8)
            for forbidden in ["Button(\"Open session\")", "Button(\"Show session\")", "Button(\"Open in Claude\")", "Button(\"Resume session\")", "Button(\"Open in Pulsar\")"] {
                XCTAssertFalse(text.contains(forbidden), "\(surface): \(forbidden)")
            }
            XCTAssertFalse(text.contains(".openSession("), surface)
        }
        let routing = try String(contentsOf: sources.appendingPathComponent("Support/SessionLink.swift"), encoding: .utf8)
        let defaultsRoute = try XCTUnwrap(routing.components(separatedBy: "@MainActor static func openInClaudeApp").first)
        XCTAssertFalse(defaultsRoute.contains("HeadlessSessionLogs.shared.open"))
        XCTAssertFalse(defaultsRoute.contains(".openSession("))
        XCTAssertFalse(defaultsRoute.contains("NSWorkspace.shared.open"))
        XCTAssertTrue(routing.contains("guard developerActions(), canOpen(id)"))
        let suite = "Pulsar.ActionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(SessionLink.developerActions(in: defaults))
        defaults.set(true, forKey: SessionLink.developerActionsKey)
        XCTAssertTrue(SessionLink.developerActions(in: defaults))
    }

    func testContextIsShortAndCLIDraftNeverSubmits() {
        let context = SessionLink.contextLine(title: "Sample task\nOther line", status: "Waiting for review\nChoose a direction")
        XCTAssertEqual(context, "About Sample task Other line: Waiting for review Choose a direction")
        let hostile = SessionLink.contextLine(title: "/Users/sample/secret.md", status: "Pending tool /private/tmp/evidence.json")
        XCTAssertEqual(hostile, "About this work: Please review its current status.")
        let model = NativeChatModel(resolve: { XCTFail("Staging must never start the CLI"); return nil })
        model.stage(context)
        XCTAssertEqual(model.draft, context)
        XCTAssertTrue(model.entries.isEmpty)
        XCTAssertFalse(model.busy)
    }

    func testVersionedWebComposerPrefillsWithoutSendingAndUnknownShapeRefuses() throws {
        for shape in ["rich", "textarea", "unknown", "future"] {
            let page = try XCTUnwrap(JSContext())
            page.evaluateScript("""
                var window = { sends: 0, getSelection: () => ({removeAllRanges:()=>{}, addRange:()=>{}, collapseToEnd:()=>{}}) };
                var shape = '\(shape)';
                var editor = { tagName: shape === 'textarea' ? 'TEXTAREA' : 'DIV', value: '',
                    disabled:false, readOnly:false, closest:()=>null,
                    matches: s => shape === 'rich' || shape === 'future',
                    getAttribute: key => key === 'placeholder' ? 'Message Claude' : null,
                    focus:()=>{}, setSelectionRange:()=>{}, dispatchEvent:()=>{} };
                var form = {querySelectorAll: selector => selector === 'form' ? [form] : [editor]};
                var document = {
                    querySelector: selector => selector === 'main' ? form : shape === 'future' ? {content:'999'} : null,
                    querySelectorAll: selector => selector === 'form' ? [form] : [editor],
                    createRange:()=>({selectNodeContents:()=>{}}),
                    execCommand:(command, unused, text)=>{editor.value += text; return true;}
                };
                function InputEvent(type, properties) { this.type=type; }
                """)
            let line = SessionLink.contextLine(title: "Sample", status: "Ready for review")
            let result = page.evaluateScript(OrchestratorComposer.draftInsertion(line))?.toString()
            XCTAssertNil(page.exception, page.exception?.toString() ?? "")
            XCTAssertEqual(result, ["rich", "textarea"].contains(shape) ? "inserted" : "unsupported-version")
            XCTAssertEqual(page.evaluateScript("window.sends")?.toInt32(), 0)
            XCTAssertEqual(page.evaluateScript("editor.value")?.toString(), ["rich", "textarea"].contains(shape) ? line : "")
            if ["rich", "textarea"].contains(shape) {
                XCTAssertEqual(page.evaluateScript(OrchestratorComposer.draftInsertion(line))?.toString(), "inserted")
                XCTAssertEqual(page.evaluateScript("editor.value")?.toString(), line + "\n\n" + line)
                XCTAssertEqual(page.evaluateScript("window.sends")?.toInt32(), 0)
            }
        }
    }

    // The real permission card's secondary action changes the Orchestrator draft
    // in the isolated screenshot process; no approval, CLI or live web page is used.
    func testAskOrchestratorButtonHasVisibleEffectOffscreen() async throws {
        guard UISnapshotMode.enabled else { throw XCTSkip("Runs with the isolated offscreen screenshot suite") }
        _ = NSApplication.shared
        let defaults = UISnapshotMode.defaults
        let old = defaults.object(forKey: NativeChatSettings.fallbackKey)
        defaults.set(false, forKey: NativeChatSettings.fallbackKey)
        let previousDraft = NativeChatModel.shared.draft
        defer {
            NativeChatModel.shared.draft = previousDraft
            if let old { defaults.set(old, forKey: NativeChatSettings.fallbackKey) }
            else { defaults.removeObject(forKey: NativeChatSettings.fallbackKey) }
        }
        let center = PermissionCenter(home: UISnapshotMode.isolatedHome)
        let prompt = PermissionPrompt(id: "sample-action", session: "sample-session", name: "Sample read",
            tool: "Read", command: "sample.txt", project: "/sample", input: Data("{}".utf8), hosted: true)
        let host = NSHostingView(rootView: PermissionCard(prompt: prompt, center: center).frame(width: 600, height: 400))
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(prior, forAttribute: enhanced) }
        try await SafeSleep.sleep(.milliseconds(150))
        host.layoutSubtreeIfNeeded()
        func press(_ object: AnyObject, depth: Int = 0) -> Bool {
            guard depth < 40 else { return false }
            if object.accessibilityLabel?() == "Ask Orchestrator", object.accessibilityPerformPress?() == true { return true }
            return (object.accessibilityChildren?() ?? []).contains { press($0 as AnyObject, depth: depth + 1) }
        }
        let count = NativeChatModel.shared.entries.count
        XCTAssertTrue(press(host))
        XCTAssertTrue(NativeChatModel.shared.draft.contains("About Sample read: sample.txt"))
        XCTAssertEqual(NativeChatModel.shared.entries.count, count)
        XCTAssertFalse(window.isOnAnyScreen)
    }
}
