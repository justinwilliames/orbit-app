import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// Press the shipping controls, not replicas, in an isolated, invisible window.
@MainActor
final class NeedsYouActionTests: XCTestCase {
    private enum Action: String, CaseIterable {
        case review, option, reply, edit, saveEdit, confirm, cancel, sendAnswer, snooze, healthReview
        case allowOnce, deny, alwaysAllow, continueRecovery, stopRecovery, resumeRecovery
    }
    private func tree(_ value: AnyObject, depth: Int = 0) -> [AnyObject] {
        guard depth < 40 else { return [] }
        return [value] + (value.accessibilityChildren?() ?? []).flatMap { tree($0 as AnyObject, depth: depth + 1) }
    }
    private func press(_ label: String, in host: NSView) throws {
        let control = try XCTUnwrap(tree(host).first { $0.accessibilityLabel?() == label }, label)
        XCTAssertTrue(control.accessibilityPerformPress?() ?? false, label)
    }
    private func settle(_ host: NSView) async throws {
        host.layoutSubtreeIfNeeded(); host.window?.displayIfNeeded()
        try await SafeSleep.sleep(nanoseconds: 80_000_000)
        host.layoutSubtreeIfNeeded()
    }
    private func labels(_ host: NSView) -> String {
        tree(host).flatMap { object -> [String] in
            var result = [String]()
            if let label = object.accessibilityLabel?() { result.append(label) }
            if let value = object as? NSObject, value.responds(to: NSSelectorFromString("accessibilityValue")),
               let text = value.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String { result.append(text) }
            return result
        }.joined(separator: "\n")
    }
    func testEveryNeedsYouActionKindProducesVisibleEffectOffscreen() async throws {
        guard UISnapshotMode.enabled else { throw XCTSkip("Run with PULSAR_UI_SNAPSHOTS for isolated UI actions") }
        _ = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let old = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(old, forAttribute: enhanced) }
        let health = SystemHealthModel.shared, recovery = StallRecoveryService.shared
        let healthBefore = health.snapshot
        let oldPresentation = ModuleLayoutStore.shared.revealPresentation
        ModuleLayoutStore.shared.revealPresentation = { _ in true }
        defer {
            health.snapshot = healthBefore; health.reviewSheet = false
            recovery.installUISnapshot([])
            ModuleLayoutStore.shared.revealPresentation = oldPresentation
        }
        var checked = Set<Action>()
        for action in Action.allCases.filter({ ![.healthReview, .allowOnce, .deny, .alwaysAllow, .continueRecovery, .stopRecovery, .resumeRecovery].contains($0) }) {
            health.snapshot = HealthSnapshot(); recovery.installUISnapshot([])
            let home = FileManager.default.temporaryDirectory.appendingPathComponent("attention-actions-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: home) }
            let center = PermissionCenter(home: home)
            let connection = ClaudeConnection(status: ClaudeCLIStatus(loggedIn: true, verifiedAt: Date()))
            let inbox = AnswerInbox(outbox: InboxOutbox(home: home), connection: connection)
            var ask = InboxAsk(id: "sample", version: 1, mission: "Sample work", question: "Which sample direction?", kind: .decision,
                options: ["Ocean", "Forest"], target: .init(cli_session_id: "sample-session"), waiting_on: "user", state: .open, updatedAt: "")
            ask.preview = .init(text: "Sample draft.", sha256: InboxOutbox.hash("Sample draft."))
            if action == .reply { ask.kind = .reply }
            if action == .confirm || action == .cancel {
                ask.options = [] // Exercise the explicit preview-confirmation path, not option approval.
                ask.kind = .approve_outward; ask.action = .init(verb: .post, target: "sample project")
            }
            var asks = [ask]
            if action == .review {
                var other = ask; other.id = "second"; other.question = "Which second direction?"; other.options = ["Cedar", "Maple"]
                asks.append(other)
            }
            inbox.installUISnapshot(.init(asks: asks))
            let view: AnyView
            var permissionID: String?
            if [.allowOnce, .deny, .alwaysAllow].contains(action) {
                let data = try JSONSerialization.data(withJSONObject: ["session": "sample-session", "name": "Sample permission", "cwd": home.path,
                    "tool_name": "Bash", "input": ["command": "echo READY"]])
                permissionID = center.enqueue(data, completion: { _ in })
                view = AnyView(PermissionCard(prompt: try XCTUnwrap(center.pending.first), center: center))
            } else {
                if action == .healthReview { health.snapshot.alerts = ["Pulsar is using CPU"] }
                if [.continueRecovery, .stopRecovery, .resumeRecovery].contains(action) {
                    recovery.installUISnapshot([.init(id: "sample-recovery", title: "Sample recovery", cause: .spinning,
                        detail: "Repeated work needs review", stuck: false, canResume: true, canStop: true)])
                }
                view = AnyView(AnswerInboxView(inbox: inbox, permissions: center))
            }
            let savedDeveloperActions = UISnapshotMode.defaults.object(forKey: SessionLink.developerActionsKey)
            UISnapshotMode.defaults.set(action == .resumeRecovery, forKey: SessionLink.developerActionsKey)
            defer {
                if let savedDeveloperActions { UISnapshotMode.defaults.set(savedDeveloperActions, forKey: SessionLink.developerActionsKey) }
                else { UISnapshotMode.defaults.removeObject(forKey: SessionLink.developerActionsKey) }
            }
            let host = NSHostingView(rootView: view.frame(width: 760, height: 900).defaultAppStorage(UISnapshotMode.defaults))
            let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host; window.orderBack(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            try await settle(host)
            switch action {
            case .review:
                XCTAssertFalse(labels(host).contains("Cedar"))
                try press("Review Which second direction?", in: host)
                try await settle(host)
                XCTAssertTrue(labels(host).contains("Cedar"))
            case .option:
                try press("Ocean", in: host)
                try await settle(host)
                let option = try XCTUnwrap(tree(host).first { $0.accessibilityLabel?() == "Ocean" })
                let value = (option as? NSObject)?.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String
                XCTAssertEqual(value, "Selected")
            case .reply, .edit, .saveEdit:
                try press(action == .reply ? "Reply" : "Edit", in: host)
                try await settle(host)
                XCTAssertTrue(labels(host).contains(action == .reply ? "Save reply" : "Save edit"))
                if action == .saveEdit {
                    try press("Save edit", in: host); try await settle(host)
                    XCTAssertTrue(labels(host).contains("Answers are disabled in UI snapshots"))
                }
            case .confirm, .cancel:
                try press("Review: Post → sample project", in: host)
                try await settle(host)
                XCTAssertTrue(labels(host).contains("Confirm Post → sample project"))
                if action == .cancel {
                    try press("Cancel", in: host); try await settle(host)
                    XCTAssertFalse(labels(host).contains("Confirm Post → sample project"))
                } else {
                    try press("Confirm Post → sample project", in: host); try await settle(host)
                    XCTAssertTrue(labels(host).contains("Answers are disabled in UI snapshots"))
                }
            case .snooze:
                try press("Snooze", in: host)
                XCTAssertNotNil(inbox.snoozed[ask.id])
                try await settle(host)
                XCTAssertFalse(labels(host).contains(ask.question))
            case .sendAnswer:
                try press("Ocean", in: host); try await settle(host)
                try press("Save answer", in: host); try await settle(host)
                // The isolated harness refuses delivery visibly; real delivery is covered by AnswerInboxTests.
                XCTAssertTrue(labels(host).contains("Answers are disabled in UI snapshots"))
            case .healthReview:
                let before = health.reviewRequest
                try press("Review System Health", in: host)
                XCTAssertNotEqual(health.reviewRequest, before)
                XCTAssertEqual(health.reviewSection, .cpu)
                XCTAssertEqual(ModuleLayoutStore.shared.focused, .systemHealth)
            case .allowOnce, .deny, .alwaysAllow:
                let label = action == .allowOnce ? "Allow once" : action == .deny ? "Deny" : "Always allow in \(home.path): Bash(echo READY)"
                try press(label, in: host)
                XCTAssertTrue(center.pending.isEmpty)
                XCTAssertEqual(center.prompts.first { $0.id == permissionID }?.state, action == .deny ? "denied" : "allowed")
            case .continueRecovery, .stopRecovery, .resumeRecovery:
                try press(action == .continueRecovery ? "Let it continue" : action == .stopRecovery ? "Stop it" : "Resume worker", in: host)
                XCTAssertNotNil(recovery.actionStatus["sample-recovery"])
                try await settle(host)
                XCTAssertTrue(labels(host).contains("Recovery actions are disabled in previews."))
            }
            XCTAssertFalse(window.isOnAnyScreen)
            checked.insert(action)
        }
        XCTAssertEqual(checked, Set(Action.allCases.filter { ![.healthReview, .allowOnce, .deny, .alwaysAllow, .continueRecovery, .stopRecovery, .resumeRecovery].contains($0) }))
    }
    func testRoutingApplyAndDismissProduceVisibleStateOffscreen() async throws {
        _ = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        for action in ["Apply", "Dismiss"] {
            let home = FileManager.default.temporaryDirectory.appendingPathComponent("attention-routing-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: home) }
            let review = RoutingReview(home: home)
            try FileManager.default.createDirectory(at: review.managed, withIntermediateDirectories: true)
            let policy = try RoutingPolicy.bundled(home: home)
            try JSONEncoder().encode(policy).write(to: review.managed.appendingPathComponent("policy.json"))
            try "# Sample delegation\n".write(to: review.managed.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
            let proposal = try XCTUnwrap(review.makeProposal(policy: policy, skill: "# Sample delegation\n",
                catalogs: [.init(provider: .claude, models: ["claude-sonnet-99-1"], source: "Generic fixture")], outcomes: [], monthly: false))
            try review.save(proposal)
            let watch = ModelWatchService(review: review)
            let host = NSHostingView(rootView: RoutingProposalCard(watch: watch).frame(width: 760, height: 600))
            let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host; window.orderBack(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            try await settle(host)
            XCTAssertNotNil(watch.proposal)
            try press(action, in: host)
            XCTAssertNil(watch.error)
            XCTAssertNil(watch.proposal, "The action must remove the routing card")
            try await settle(host)
            XCTAssertFalse(labels(host).contains("Review model routing update"))
            XCTAssertFalse(window.isOnAnyScreen)
        }
    }

    func testHotfixCardsLightAndDarkScreenshots() async throws {
        guard UISnapshotMode.enabled, let path = ProcessInfo.processInfo.environment["PULSAR_HOTFIX_SCREENSHOTS"] else {
            throw XCTSkip("Isolated hotfix capture only")
        }
        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let health = SystemHealthModel.shared, recovery = StallRecoveryService.shared
        let before = health.snapshot
        defer { health.snapshot = before; recovery.installUISnapshot([]) }
        let center = PermissionCenter(home: UISnapshotMode.isolatedHome)
        let inbox = AnswerInbox(outbox: InboxOutbox(home: UISnapshotMode.isolatedHome),
            connection: ClaudeConnection(status: .init(loggedIn: true, verifiedAt: Date())))
        let ask = InboxAsk(id: "sample-screenshot", version: 1, mission: "Sample design", question: "Which sample palette?", kind: .decision,
            options: ["Ocean", "Forest"], target: .init(cli_session_id: "sample-session"), waiting_on: "user", state: .open, updatedAt: "")
        inbox.installUISnapshot(.init(asks: [ask]))
        let prompt = PermissionPrompt(id: "sample-permission", session: "sample-session", name: "Sample build check", tool: "Bash",
            command: "scripts/check.sh", project: "/sample/project", input: Data("{}".utf8), hosted: true)
        health.snapshot.alerts = ["Pulsar is using 10.0% CPU"]
        recovery.installUISnapshot([.init(id: "sample-recovery", title: "Sample review", cause: .spinning,
            detail: "Repeated work needs review", stuck: false, canResume: false, canStop: false)])
        for scheme in [ColorScheme.light, .dark] {
            for (name, content, height) in [
                ("permission-card", AnyView(PermissionCard(prompt: prompt, center: center)), 420.0),
                ("needs-cards", AnyView(AnswerInboxView(inbox: inbox, permissions: center)), 900.0)
            ] {
                let host = NSHostingView(rootView: content.padding(16).frame(width: 760, height: height)
                    .background(DesignTokens.surface).preferredColorScheme(scheme).defaultAppStorage(UISnapshotMode.defaults))
                let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
                window.contentView = host; window.orderBack(nil)
                defer { window.orderOut(nil); window.contentView = nil }
                try await settle(host)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name)-\(scheme == .light ? "light" : "dark").png"))
                XCTAssertFalse(window.isOnAnyScreen)
            }
        }
    }

    func testFinishSetupRevealsSetupInOffscreenWorkspace() async throws {
        guard UISnapshotMode.enabled else { throw XCTSkip("Isolated setup action only") }
        _ = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        let defaults = UISnapshotMode.defaults
        let keys = ["onboarding.complete", "onboarding.skipped", "onboarding.skipConfirmed", NativeChatSettings.fallbackKey]
        let saved = Dictionary(uniqueKeysWithValues: keys.compactMap { key in defaults.object(forKey: key).map { (key, $0) } })
        defer {
            for key in keys {
                if let value = saved[key] { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.set(false, forKey: "onboarding.complete")
        defaults.set(true, forKey: "onboarding.skipped")
        defaults.set(true, forKey: "onboarding.skipConfirmed")
        defaults.set(false, forKey: NativeChatSettings.fallbackKey)
        ModuleLayoutStore.shared.hide(.slack)
        let store = AgentMapStore(clearedURL: UISnapshotMode.isolatedHome.appendingPathComponent("setup-cleared.json"),
            markDoneURL: UISnapshotMode.isolatedHome.appendingPathComponent("setup-done.json"))
        let host = NSHostingView(rootView: CommandCentreView(store: store, slack: SlackWebModel(), setup: SetupModel(), viewModel: DashboardViewModel())
            .defaultAppStorage(defaults).frame(width: 1280, height: 900))
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await settle(host)
        try press("Finish setup", in: host)
        XCTAssertFalse(defaults.bool(forKey: "onboarding.skipped"))
        try await settle(host)
        XCTAssertTrue(labels(host).contains("Welcome to Orbit") || labels(host).contains("Checking setup…"), "Setup must be visible after the action")
        XCTAssertFalse(labels(host).contains("Finish later"))
        XCTAssertFalse(window.isOnAnyScreen)
    }

}
