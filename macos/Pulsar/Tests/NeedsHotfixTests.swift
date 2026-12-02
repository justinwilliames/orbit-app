import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import Pulsar

@MainActor
final class NeedsHotfixTests: XCTestCase {
    private let hostile = "Spinning suspected · Polling/sleep calls 5x · Outside brief area /Users/sample/project/NOTES.md /private/tmp/evidence.jsonl ~/state.json Main.swift Pending tool " + String(repeating: "evidence ", count: 80)
    func testPluralisationUsesOneSharedHelper() {
        XCTAssertEqual(CountLabel.work(sessions: 1, agents: 0), "1 session · 0 agents")
        XCTAssertEqual(CountLabel.work(sessions: 2, agents: 1), "2 sessions · 1 agent")
        XCTAssertEqual(plural(0, "session"), "0 sessions")
        XCTAssertEqual(plural(2, "agent"), "2 agents")
    }
    func testSessionStatesAndSignalsNeverCreateAsksAndCountMatchesRows() {
        let now = Date()
        let sessions = LiveSession.State.allFixtureStates.map {
            LiveSession(id: $0.rawValue, title: "Finished work?", state: $0, status: hostile, startedAt: now, lastActivityAt: now)
        }
        let live = LiveSessionsSnapshot(sessions: sessions)
        var mine = InboxAsk(id: "mine", version: 1, mission: "Sample", question: "Choose a direction?", kind: .decision,
            options: ["Ocean", "Forest"], target: .init(), waiting_on: "user", state: .open, updatedAt: "")
        var other = mine; other.id = "other"; other.waiting_on = "Someone else"
        let prompt = PermissionPrompt(id: "p", session: "sample", name: hostile, tool: "Bash", command: hostile, project: hostile, input: Data(), hosted: true)
        let empty = InboxSnapshot()
        XCTAssertEqual(empty.attentionCount(live, permissions: [prompt], recoveryCount: 3, hasProposal: true, healthCount: 2), 0)
        XCTAssertTrue(empty.waitingSessions(live).isEmpty)
        let snapshot = InboxSnapshot(ownerName: "Sam Rivera", asks: [mine, other])
        XCTAssertEqual(snapshot.attentionCount(live), snapshot.asks.filter { snapshot.group(for: $0) == .needs }.count)
        XCTAssertEqual(snapshot.needsYou.map(\.id), ["mine"])
        mine.waiting_on = "sAm"
        XCTAssertEqual(InboxSnapshot(ownerName: "Sam Rivera", asks: [mine]).needsYou.count, 1)
        for owner in ["you", "me", "someone else"] {
            mine.waiting_on = owner
            XCTAssertTrue(InboxSnapshot(ownerName: "Sam Rivera", asks: [mine]).needsYou.isEmpty)
        }
    }
    func testPresetsWidthsMigrationCustomPreservationAndReset() throws {
        let name = "NeedsHotfix.layout." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleLayoutStore(defaults: defaults)
        XCTAssertEqual(store.layout, .preset(.default))
        XCTAssertEqual(ModulePreset.allCases.map(\.rawValue), ["Default", "Comms", "Map focus"])
        store.resizeColumns(0, delta: 0.02, initial: store.layout.widths); store.persist()
        let defaultWidths = store.layout.widths
        store.apply(.comms)
        XCTAssertEqual(store.layout.hidden, [.missions, .map, .systemHealth])
        XCTAssertTrue(store.layout.collapsed.isEmpty)
        store.resizeColumns(1, delta: -0.03, initial: store.layout.widths); store.persist()
        let commsWidths = store.layout.widths
        store.apply(.default); XCTAssertEqual(store.layout.widths, defaultWidths)
        store.apply(.comms); XCTAssertEqual(store.layout.widths, commsWidths)
        let relaunched = ModuleLayoutStore(defaults: defaults)
        relaunched.apply(.default); XCTAssertEqual(relaunched.layout.widths, defaultWidths)
        store.drop(.chat, at: .swap(.missions)); store.savePreset("Personal")
        let custom = store.layout
        store.applySaved("Personal")
        XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, custom)
        defaults.set("Retired layout", forKey: ModuleLayoutStore.storageKey + ".selected")
        let migrated = ModuleLayoutStore(defaults: defaults)
        XCTAssertEqual(migrated.layout, .preset(.default))
        XCTAssertEqual(migrated.savedPresets["Personal"], custom)
        XCTAssertEqual(defaults.string(forKey: ModuleLayoutStore.storageKey + ".selected"), ModulePreset.default.rawValue)
        XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, .preset(.default))
        store.reset(); XCTAssertEqual(store.layout, .preset(.default))
        var legacy = ModuleLayout(columns: [[.map, .chat], [.missions], [.cast, .slack, .systemHealth]], widths: [0.42, 0.34, 0.24], collapsed: [.cast], hidden: [.systemHealth])
        defaults.removeObject(forKey: ModuleLayoutStore.storageKey + ".selected")
        defaults.set(try JSONEncoder().encode(legacy), forKey: ModuleLayoutStore.storageKey)
        XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, .preset(.default))
        defaults.set(try JSONEncoder().encode(["Personal old arrangement": legacy]), forKey: ModuleLayoutStore.storageKey + ".presets")
        XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, legacy)
        legacy.widths = [0.30, 0.40, 0.30]
        defaults.set(try JSONEncoder().encode(legacy), forKey: ModuleLayoutStore.storageKey)
        XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, legacy, "Unlabelled saved custom geometry stays untouched")
    }
    private func strings(_ object: AnyObject, depth: Int = 0) -> [String] {
        guard depth < 45 else { return [] }
        var result: [String] = []
        if let label = object.accessibilityLabel?() { result.append(label) }
        if let value = object as? NSObject, value.responds(to: NSSelectorFromString("accessibilityValue")),
           let text = value.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String { result.append(text) }
        for child in object.accessibilityChildren?() ?? [] { result += strings(child as AnyObject, depth: depth + 1) }
        return result
    }
    func testEveryEvidenceCardRowAndNoticeRendersWithoutRawData() async throws {
        _ = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let before = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(before, forAttribute: enhanced) }
        let health = SystemHealthModel()
        health.snapshot.alerts = [hostile]; health.snapshot.selfSample = [hostile]; health.stopError = hostile
        let prompt = PermissionPrompt(id: "fixture", session: "fixture", name: hostile, tool: hostile, command: hostile, project: hostile, input: Data(hostile.utf8), hosted: true)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let inbox = AnswerInbox(outbox: InboxOutbox(home: home), connection: ClaudeConnection(status: .init(loggedIn: true, verifiedAt: Date())))
        let kinds: [InboxAsk.Kind] = [.decision, .reply, .approve_outward, .permission, .signin, .tap, .info]
        let asks = kinds.enumerated().map { index, kind in
            InboxAsk(id: "fixture-\(index)", version: 1, mission: hostile, question: hostile, kind: kind, options: [hostile], target: .init(),
                waiting_on: "user", preview: .init(text: hostile, sha256: String(repeating: "a", count: 64)), state: .open, updatedAt: "")
        }
        // installUISnapshot is reserved for the isolated screenshot harness. Disk-backed
        // refresh also works in ordinary test runs, without any shared personal stores.
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude/pulsar"), withIntermediateDirectories: true)
        try JSONEncoder().encode(InboxDocument(schema: 2, updatedAt: "", asks: asks)).write(to: home.appendingPathComponent(".claude/pulsar/asks.json"))
        if UISnapshotMode.enabled { inbox.installUISnapshot(await inbox.outbox.load()) }
        else { await inbox.refresh() }
        let node = AgentNode(id: "fixture", title: hostile, depth: 0, role: .program, region: nil, state: .running, detail: hostile, openPRs: 0, lastActivityAt: 0, children: [])
        let item = WorkloadCardItem(node: node)
        var request = SessionLaunchRequest(id: "fixture", title: hostile, brief: hostile, cwd: home.path, worktree: false, requested_by: hostile)
        request.parent = "fixture"
        let entry = SessionLaunchQueueEntry(request: request, result: .init(status: .queued, reason: hostile), parentTitle: hostile)
        var surfaces: [AnyView] = []
        surfaces.append(AnyView(AnswerInboxView(inbox: inbox, initialAskID: asks[0].id, previewInitiallyExpanded: true)))
        surfaces.append(AnyView(PermissionCard(prompt: prompt, center: PermissionCenter(home: home))))
        surfaces.append(AnyView(PermissionSummary(center: PermissionCenter(home: home))))
        surfaces.append(AnyView(SystemHealthView(model: health, fixture: true)))
        surfaces.append(AnyView(LiveReaderBanner(error: hostile, freshness: hostile, retry: {})))
        surfaces.append(AnyView(PaneHealthBanner(pane: "Orchestrator", signedIn: true, failed: true, offline: false, updatedAt: nil, retry: {})))
        let source = SessionSource(id: "fixture", title: hostile, section: hostile, status: hostile)
        surfaces.append(AnyView(CommandCentreSessionCard(source: source, status: hostile, size: CGSize(width: 600, height: 240))))
        surfaces.append(AnyView(SessionSourceChip(source: source)))
        surfaces.append(AnyView(FullAnswerPanel(inbox: inbox, ask: asks[0])))
        surfaces.append(AnyView(WorkloadCard(item: item, selected: true, open: {}) { EmptyView() }))
        surfaces.append(AnyView(LaunchRequestList(entries: [entry], notices: [.init(requestId: "fixture", sessionId: "fixture", title: hostile, startedAt: Date())], approve: { _ in }, dismiss: { _ in })))
        for ask in asks { surfaces.append(AnyView(AnswerInboxView(inbox: inbox, initialAskID: ask.id, previewInitiallyExpanded: true))) }
        let forbidden = try NSRegularExpression(pattern: #"(?i)/Users/|/private/|~/|\.(md|jsonl?|swift)\b|pending tool|brief area|polling|spinning suspected"#)
        for (index, surface) in surfaces.enumerated() {
            let host = NSHostingView(rootView: surface.frame(width: 800, height: 900))
            let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host; window.orderBack(nil)
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            try await SafeSleep.sleep(.milliseconds(60))
            let text = strings(host)
            if index == 2 { XCTAssertTrue(text.isEmpty, "Automatic permission summary stays hidden") }
            else { XCTAssertFalse(text.isEmpty, "Surface \(index) must be inspected") }
            for line in text {
                XCTAssertNil(forbidden.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)), "Surface \(index): \(line)")
                XCTAssertLessThanOrEqual(line.count, 140, "Surface \(index): long evidence escaped")
            }
            XCTAssertFalse(window.isOnAnyScreen)
            window.orderOut(nil); window.contentView = nil
        }
    }
}

private extension LiveSession.State {
    static var allFixtureStates: [Self] { [.thinking, .tool, .waiting_on_user, .idle, .ended] }
}
