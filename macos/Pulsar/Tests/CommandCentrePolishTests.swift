import AppKit
import CoreText
import SwiftUI
import WebKit
import XCTest
@testable import Pulsar

final class CommandCentrePolishTests: XCTestCase {
    func testNeedsBadgeAndWorkloadShareSessionSelection() {
        let now = Date().timeIntervalSince1970 * 1000
        func node(_ id: String, state: AgentNode.State, age: Double = 0, proposals: [Proposal] = [], prs: [PR] = []) -> AgentNode {
            AgentNode(id: id, title: id, depth: 0, role: .program, region: nil,
                      state: state, detail: "Choose an approach", openPRs: prs.count,
                      prs: prs, proposals: proposals, lastActivityAt: now - age, children: [])
        }
        let asking = node("local_asking", state: .waiting,
                          proposals: [Proposal(id: "proposal", title: "Suggested work", createdAt: now)])
        let review = node("local_review", state: .done, prs: [PR(number: 1, url: nil, state: "OPEN")])
        let quiet = node("local_quiet", state: .waiting, age: 4 * 24 * 60 * 60 * 1000)
        let moving = node("local_moving", state: .running, prs: [PR(number: 2, url: nil, state: "OPEN")])
        let olderRun = node("local_older", state: .waiting)
        var latest = asking
        latest.olderRuns = [olderRun]
        let snapshot = AgentMapSnapshot(sections: [AgentSection(id: "work", name: "Work", roots: [latest, review, quiet, moving])],
                                        workloadNodes: [asking, review, quiet, moving, olderRun])

        XCTAssertEqual(snapshot.needs.count, 4)
        XCTAssertEqual(snapshot.quietNeeds.count, 1)
        let waitingCards = snapshot.needsSessions()
        XCTAssertEqual(Set(waitingCards.map(\.id)), ["local_asking", "local_review", "local_older"])
        XCTAssertEqual(snapshot.needsSessionCount, waitingCards.count)
    }

    @MainActor
    func testMissionSelectionRefreshKeepsHistoryAndIdentity() throws {
        let now = Date()
        let first = MissionAsk(id: "one", title: "Notebook export: archive", createdAt: now, updatedAt: now, status: "Queued")
        var later = first
        later.id = "two"; later.updatedAt = now.addingTimeInterval(1); later.status = "In build"
        let model = WorkloadPresentation()
        let original = try XCTUnwrap(MissionEngine.group([first]).first)
        model.open(.mission(original), in: [.mission(original)])
        let updated = try XCTUnwrap(MissionEngine.group([first, later]).first)
        model.refresh([[.mission(updated)]])
        XCTAssertEqual(model.selection?.id, original.id)
        XCTAssertEqual(model.selection?.mission?.history.count, 2)
        XCTAssertEqual(model.selection?.summary, "In build")
    }

    @MainActor
    func testActiveScopeAndRoutineCountExcludeTuckedAndArchivedRuns() throws {
        let now = Date().timeIntervalSince1970 * 1000
        func run(_ id: String, state: AgentNode.State = .running) -> AgentNode {
            AgentNode(id: id, title: "Routine", depth: 0, role: .program, region: nil, state: state,
                detail: "", openPRs: 0, lastActivityAt: now, scheduledTaskId: "routine", children: [])
        }
        let snapshot = AgentMapSnapshot(workloadNodes: [run("one"), run("two"), run("tucked"), run("archived", state: .archived)])
        let tucked: (String) -> Bool = { $0 == "tucked" }
        XCTAssertEqual(Set(snapshot.activeScope(tucked: tucked).map(\.id)), ["one", "two"])
        XCTAssertEqual(WorkloadCardItem.runLabel(99), "×99")
        XCTAssertEqual(WorkloadCardItem.runLabel(100), "99+")
    }

    @MainActor
    func testCommandCentreReservesReadableCardsOutsideOrbit() {
        let size = CGSize(width: 1200, height: 800)
        let geometry = CommandCentreGeometry(size: size, targets: [SessionSource(id: "one", title: "One")], hops: [])
        XCTAssertEqual(geometry.cardWidth, 240)
        XCTAssertEqual(geometry.cardHeight, 132)
        XCTAssertEqual(geometry.outerRadius, 208)
        XCTAssertEqual(geometry.orchestrator.y, geometry.centre.y - 176, accuracy: 0.01)
        XCTAssertEqual(geometry.orchestrator.x, geometry.centre.x, accuracy: 0.01)
        XCTAssertEqual(geometry.points.first?.x, 936.5)
        XCTAssertEqual(CommandCentreGeometry(size: size, targets: [], hops: []).outerRadius, 208)
        XCTAssertNotNil(Icon.image(.list))
    }

    func testSourceResolvesSnapshotTitlesAndOlderRuns() {
        let older = AgentNode(id: "local_older", title: "Earlier run", depth: 0, role: .program, region: nil,
                              state: .idle, detail: "", openPRs: 0, lastActivityAt: 0, children: [])
        let node = AgentNode(id: "local_current", title: "Current run", depth: 0, role: .program, region: nil,
                             state: .idle, detail: "", openPRs: 0, lastActivityAt: 0, olderRuns: [older], children: [])
        let snapshot = AgentMapSnapshot(sections: [AgentSection(id: "work", name: "📁 Work", roots: [node])])
        XCTAssertEqual(snapshot.source(for: "current")?.title, "Current run")
        XCTAssertEqual(snapshot.source(for: "local_older")?.title, "Earlier run")
        XCTAssertEqual(snapshot.source(for: "older")?.section, "📁 Work")
        XCTAssertNil(snapshot.source(for: "local_missing"))
    }
}

@MainActor
final class RedesignFoundationTests: XCTestCase {
    private func node(_ id: String, state: AgentNode.State = .waiting) -> AgentNode {
        AgentNode(id: id, title: "A long session title", depth: 0, role: .program, region: nil,
                  state: state, detail: "The complete source report", openPRs: 0,
                  proposals: [Proposal(id: "action", title: "Implement the suggested action", createdAt: 1)],
                  lastActivityAt: 1, children: [])
    }

    private func actionContext(_ id: String) -> SessionContext {
        var context = node(id).context
        context.suggestedReply = "Implement the suggested action"
        return context
    }

    func testBundledFamiliesAndWeightAxesResolve() throws {
        for (file, family) in [("inter-variable", "Inter"), ("bricolage-500", "Bricolage Grotesque 96pt ExtraBold"), ("jetbrains-mono-variable", "JetBrains Mono")] {
            XCTAssertEqual(BundledFonts.faces[file], family)
            for weight in (file == "bricolage-500" ? [500] : [400, 500, 600]) {
                let font = try XCTUnwrap(BundledFonts.resolvedFont(file, size: 13, weight: weight))
                XCTAssertEqual(font.familyName, family)
                let variation = CTFontCopyVariation(font) as? [NSNumber: NSNumber]
                if file == "bricolage-500" {
                    // The bundled Bricolage is a static Medium face, despite its legacy family name.
                    let traits = CTFontCopyTraits(font) as NSDictionary
                    XCTAssertEqual(try XCTUnwrap(traits[kCTFontWeightTrait] as? NSNumber).doubleValue, 0.2, accuracy: 0.001)
                } else {
                    // CoreText omits a default-valued variation (400) from this dictionary.
                    let axes = try XCTUnwrap(CTFontCopyVariationAxes(font) as? [[String: Any]])
                    let axis = try XCTUnwrap(axes.first { ($0[kCTFontVariationAxisIdentifierKey as String] as? NSNumber)?.intValue == 0x77676874 })
                    let defaultWeight = try XCTUnwrap(axis[kCTFontVariationAxisDefaultValueKey as String] as? NSNumber)
                    XCTAssertEqual((variation?[NSNumber(value: 0x77676874)] ?? defaultWeight).intValue, weight)
                }
            }
        }
    }

    func testNavigationKeepsWidthWhenBadgeCountChanges() {
        func width(_ count: Int) -> CGFloat {
            let host = NSHostingView(rootView: SegmentedNav(selection: .constant(1), items: [
                (0, "Orchestrator", 0), (1, "Missions", count), (2, "Command Centre", 0)
            ]))
            return host.fittingSize.width
        }
        XCTAssertEqual(width(128), width(0))
        // Fixed segments fit the three-column workspace minimum.
        XCTAssertLessThan(width(128) + 260, 900)
    }

    func testWindowToolbarRestoresOrbitDirectlyBeforeTitleAtMinimumWidth() async throws {
        _ = NSApplication.shared
        let name = "Pulsar.ToolbarBrand." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 120), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        defer { window.contentView = nil; window.close() }
        window.contentView = NSHostingView(rootView: DesignTokens.surface)
        let coordinator = ModuleToolbar.Coordinator(store: ModuleLayoutStore(defaults: defaults), viewModel: DashboardViewModel())
        coordinator.install(on: window); window.orderBack(nil)
        try await SafeSleep.sleep(.milliseconds(80))
        let items = try XCTUnwrap(window.toolbar?.items)
        let mark = try XCTUnwrap(items.first { $0.itemIdentifier.rawValue == "Pulsar.mark" }?.view)
        let voice = try XCTUnwrap(items.first { $0.itemIdentifier.rawValue == "Pulsar.voice" }?.view)
        XCTAssertTrue(mark is NSHostingView<PulsarToolbarTitle>)
        let rect = mark.convert(mark.bounds, to: nil)
        XCTAssertLessThan(rect.maxX, voice.convert(voice.bounds, to: nil).minX)
        XCTAssertLessThan(rect.minX, 160)
        XCTAssertLessThanOrEqual(mark.frame.width, mark.fittingSize.width + 1)
        let text = UISnapshotHarness.visibleText(in: window)
        XCTAssertTrue(text.contains("pulsar"), text)
        XCTAssertFalse(window.isOnAnyScreen)
    }

    func testLegacyNativeToolbarKeepsWidthWhenBadgeChanges() async throws {
        _ = NSApplication.shared
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 520),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.minSize = NSSize(width: 900, height: 520)
        window.contentView = NSHostingView(rootView: DesignTokens.surface.frame(minWidth: 900, minHeight: 520))
        let coordinator = UnifiedToolbar.Coordinator()
        coordinator.views = [
            AnyView(SegmentedNav(selection: .constant(1), items: [(0, "Orchestrator", 0), (1, "Missions", 128), (2, "Command Centre", 0)])),
            AnyView(HStack(spacing: DesignTokens.Space.xs) {
                Button {} label: { HStack { Icon(.volume2); Text("Voice") } }.buttonStyle(SecondaryButtonStyle())
                Button {} label: { Icon(.messagesSquare) }.buttonStyle(SecondaryButtonStyle())
                Button {} label: { Icon(.settings) }.buttonStyle(GhostButtonStyle())
            })
        ]
        coordinator.install(on: window)
        window.setContentSize(NSSize(width: 900, height: 520))
        window.orderFront(nil)
        try await SafeSleep.sleep( .milliseconds(100))
        let items = try XCTUnwrap(window.toolbar?.items)
        let navigation = try XCTUnwrap(items.first { $0.itemIdentifier.rawValue == "Pulsar.areas" }?.view)
        XCTAssertNotNil(items.first { $0.itemIdentifier.rawValue == "Pulsar.controls" }?.view)
        let navRect = navigation.convert(navigation.bounds, to: nil)
        XCTAssertEqual(navigation.frame.width, navigation.fittingSize.width, accuracy: 0.5)
        XCTAssertLessThanOrEqual(navRect.maxX, 900)
        let previousWidth = navigation.frame.width
        coordinator.views[0] = AnyView(SegmentedNav(selection: .constant(1), items: [
            (0, "Orchestrator", 0), (1, "Missions", 9999), (2, "Command Centre", 0)
        ]))
        coordinator.install(on: window)
        try await SafeSleep.sleep( .milliseconds(50))
        XCTAssertEqual(navigation.frame.width, previousWidth)
        XCTAssertEqual(navigation.frame.width, navigation.intrinsicContentSize.width, accuracy: 0.5)
        if let directory = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"],
           let frame = window.contentView?.superview, let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("toolbar-640.png"))
        }
    }

    @MainActor
    func testSessionStatesDoNotCreateMissions() {
        let store = AgentMapStore()
        store.apply(AgentMapSnapshot(workloadNodes: [node("waiting", state: .waiting), node("running", state: .running)]))
        XCTAssertTrue(store.missions.missions.isEmpty)
    }

    func testInspectorMovesWithinColumnAndClosesWhenItemDisappears() {
        let first = WorkloadCardItem(node: node("first"), section: "📁 Work")
        let second = WorkloadCardItem(node: node("second"), section: "📁 Work")
        let model = WorkloadPresentation()
        model.open(first, in: [first, second])
        model.move(-1)
        XCTAssertEqual(model.selection, first)
        model.move(1)
        XCTAssertEqual(model.selection, second)
        model.move(1)
        XCTAssertEqual(model.selection, second)
        model.refresh([[first]])
        XCTAssertNil(model.selection)
    }

    func testInspectorTemporarilyReplacesSlackOnlyBelowBreakpoint() {
        XCTAssertTrue(WorkloadPresentation.replacesSlack(width: 640, isOpen: true))
        XCTAssertTrue(WorkloadPresentation.replacesSlack(width: 1067, isOpen: true))
        XCTAssertFalse(WorkloadPresentation.replacesSlack(width: 1068, isOpen: true))
        XCTAssertFalse(WorkloadPresentation.replacesSlack(width: 640, isOpen: false))
    }

    func testCardAndNavigationRenderAtTheirContentWidths() throws {
        let n = node("local_fixture", state: .blocked)
        let item = WorkloadCardItem(node: n,
            need: NeedsItem(id: "fixture", kind: .blocked, session: n,
                            text: "Choose the approach for the next implementation. This request has a second line and more detail available in the inspector.", since: Date().addingTimeInterval(-43200).timeIntervalSince1970 * 1000),
            section: "📁 Example section")
        for appearance in [ColorScheme.light, .dark] {
            let fixture = VStack(alignment: .leading, spacing: DesignTokens.Space.lg) {
                SegmentedNav(selection: .constant(1), items: [(0, "Orchestrator", 0), (1, "Missions", 128), (2, "Command Centre", 0)])
                WorkloadCard(item: item, selected: false, open: {}) {
                    HStack(spacing: DesignTokens.Space.sm) {
                        Button("Chat") {}.buttonStyle(SecondaryButtonStyle())
                        Button("Accept") {}.buttonStyle(SecondaryButtonStyle())
                        Spacer()
                        Icon(.squareArrowOutUpRight).foregroundStyle(DesignTokens.textTertiary)
                    }
                }.frame(width: DesignTokens.Layout.column)
            }
            .padding(DesignTokens.Space.twenty)
            .foregroundStyle(DesignTokens.text)
            .background(DesignTokens.surface)
            .environment(\.colorScheme, appearance)
            let renderer = ImageRenderer(content: fixture)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.nsImage)
            XCTAssertGreaterThan(image.size.height, 200)
            XCTAssertLessThanOrEqual(image.size.width, DesignTokens.Layout.minimumWindow)
            if let directory = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                let data = try XCTUnwrap(image.tiffRepresentation)
                let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("workload-\(appearance == .dark ? "dark" : "light").png"))
            }
        }
    }

    func testReaderPreservesCompleteSourceReport() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let sessions = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/org")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let record: [String: Any] = ["sessionId": "local_fixture", "title": "Fixture",
            "postTurnSummary": ["needs_action": "Choose an approach", "status_detail": "The full status report"],
            "turnWrapUp": ["description": "The complete wrap-up"]]
        try JSONSerialization.data(withJSONObject: record).write(to: sessions.appendingPathComponent("local_fixture.json"))
        let result = try XCTUnwrap(AgentMapReader(home: home).build().workloadNodes.first)
        XCTAssertEqual(result.detail, "Choose an approach")
        XCTAssertEqual(result.sourceReport, "Ask: Choose an approach\n\nStatus: The full status report\n\nWrap-up: The complete wrap-up")
    }

    func testRequestIdentityIsStableAndChangesWithAsk() {
        XCTAssertEqual(AgentMapSnapshot.requestFingerprint("abc"), "ba7816bf8f01cfea414140de")
        XCTAssertNotEqual(AgentMapSnapshot.requestFingerprint("new ask"), AgentMapSnapshot.requestFingerprint("old ask"))
    }

    func testAcceptConfirmationSendsExactlyOnceAndPersists() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = AcceptJournal(url: root.appendingPathComponent("accepted.json"))
        var calls = 0
        let sender = OrchestratorSender(journal: persistence, deliver: { context, nonce in
            calls += 1
            XCTAssertFalse(nonce.isEmpty)
            XCTAssertTrue(OrchestratorSender.acceptedText(context, nonce: nonce).contains("Accepted: Implement the suggested action\n(via: one-click accept) [pulsar:"))
            return true
        })
        let store = AgentMapStore(clearedURL: root.appendingPathComponent("cleared.json"))
        var context = node("first").context
        context.suggestedReply = "Implement the suggested action"
        let action = AcceptedAction(requestID: "first", context: context)
        store.confirmation.request(.accept(action))
        XCTAssertEqual(store.confirmation.pending?.prompt, "Accept?")
        XCTAssertTrue(store.confirmation.cancel())
        store.confirmation.confirm(store: store, sender: sender)
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(try persistence.read().isEmpty)
        store.confirmation.request(.accept(action))
        store.confirmation.confirm(store: store, sender: sender)
        store.confirmation.confirm(store: store, sender: sender)
        sender.accept(action)
        for _ in 0..<500 where sender.phases["first"] != .sent { try await SafeSleep.sleep( .milliseconds(2)) }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(sender.phases["first"], .sent)
        XCTAssertFalse(sender.dismissedRequests.contains("first")) // Sent ✓ stays briefly on the card.
        XCTAssertEqual(try persistence.read().filter { $0.state == .confirmed }.map(\.requestID), ["first"])
        try await SafeSleep.sleep( .milliseconds(1300))
        XCTAssertTrue(sender.dismissedRequests.contains("first"))
        let reloaded = OrchestratorSender(journal: persistence)
        XCTAssertFalse(reloaded.canAccept("first"))
        XCTAssertTrue(reloaded.dismissedRequests.contains("first"))
    }

    func testDistinctAcceptsSerializeUseOfPersistentComposer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var release: CheckedContinuation<Void, Never>?
        var calls = 0
        var active = 0
        let sender = OrchestratorSender(journal: AcceptJournal(url: root.appendingPathComponent("accepted.json")), delay: { _ in }, deliver: { _, _ in
            active += 1
            calls += 1
            XCTAssertEqual(active, 1)
            if calls == 1 { await withCheckedContinuation { release = $0 } }
            active -= 1
            return true
        })
        sender.accept(AcceptedAction(requestID: "first", context: actionContext("first")))
        sender.accept(AcceptedAction(requestID: "second", context: actionContext("second")))
        for _ in 0..<100 where release == nil { await Task.yield() }
        XCTAssertEqual(calls, 1)
        release?.resume()
        try await SafeSleep.sleep( .milliseconds(120))
        for _ in 0..<100 where sender.phases["second"] != .sent || sender.phases["first"] != .sent { await Task.yield() }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(sender.accepted, ["first", "second"])
    }

    func testFailedConfirmationPersistsUnknownAndNeverRetries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = AcceptJournal(url: root.appendingPathComponent("accepted.json"))
        var calls = 0
        let sender = OrchestratorSender(journal: persistence, delay: { _ in }, deliver: { _, _ in calls += 1; return false })
        sender.accept(AcceptedAction(requestID: "failed", context: actionContext("failed")))
        for _ in 0..<100 where sender.phases["failed"] != .unconfirmed { await Task.yield() }
        sender.accept(AcceptedAction(requestID: "failed", context: actionContext("failed")))
        XCTAssertEqual(sender.phases["failed"], .unconfirmed)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(try persistence.read().map(\.state), [.unknown])
    }

    func testPageSendDispatchesOnceAndRequiresUserMessageConfirmation() async {
        var scripts: [String] = []
        var polls = 0
        let confirmed = await OrchestratorSender.submitOnce(node("first").context, nonce: "abcd1234", evaluate: { script in
            scripts.append(script)
            if script.contains("execCommand('insertText'") { return "inserted" }
            if script.contains("new KeyboardEvent") { return "dispatched" }
            polls += 1
            XCTAssertTrue(script.contains("[data-testid=\"user-message\"]"))
            XCTAssertTrue(script.contains("[pulsar:abcd1234]"))
            return polls == 2
        }, pause: {})
        XCTAssertTrue(confirmed)
        XCTAssertEqual(scripts.filter { $0.contains("new KeyboardEvent") }.count, 1)
        XCTAssertEqual(polls, 2)
        XCTAssertTrue(scripts[0].contains("before.trim()"))
        XCTAssertTrue(scripts[0].contains("execCommand('insertText', false, text)"))
    }

    func testTimeoutAndMissingComposerLeaveNoInsertedText() async {
        for insertion in ["inserted", "missing", "occupied", "partial"] {
            var dispatches = 0
            var clock = Date(timeIntervalSince1970: 0)
            let confirmed = await OrchestratorSender.submitOnce(node("first").context, nonce: "abcd1234", evaluate: { script in
                if script.contains("execCommand('insertText'") { return insertion }
                if script.contains("execCommand('delete'") { return true }
                if script.contains("new KeyboardEvent") { dispatches += 1; return "dispatched" }
                return false
            }, pause: { clock += 1 }, now: { clock })
            XCTAssertFalse(confirmed)
            XCTAssertEqual(dispatches, insertion == "inserted" ? 1 : 0)
            XCTAssertEqual(clock.timeIntervalSince1970, insertion == "inserted" ? 2 : 0)
        }
    }

    func testSubmissionExistsOnlyForExplicitUIActions() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        let submit = try NSRegularExpression(pattern: #"\.\s*(?:requestSubmit|submit|dispatchEvent)\s*\(|new\s+KeyboardEvent\s*\(|(?:key|code)\s*:\s*['\"](?:Enter|NumpadEnter)['\"]|keyCode\s*[:=]\s*(?:13|36)\b"#)
        var submissionFiles = Set<String>()
        for case let file as URL in files where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            if file.lastPathComponent != "OrchestratorSender.swift" {
                XCTAssertFalse(source.contains("sendAccepted(") || source.contains("submitOnce(") || source.contains("performSubmission("), file.lastPathComponent)
                if file.lastPathComponent != "AgentMapStore.swift" { XCTAssertFalse(source.contains("sendRemoved("), file.lastPathComponent) }
            }
            if submit.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) != nil { submissionFiles.insert(file.lastPathComponent) }
        }
        XCTAssertEqual(submissionFiles, ["OrchestratorSender.swift", "MissionRemoteDelivery.swift"])
        let remote = try String(contentsOf: sources.appendingPathComponent("CommandCentre/MissionRemoteDelivery.swift"), encoding: .utf8)
        XCTAssertEqual(remote.components(separatedBy: ".click()").count - 1, 1)
        XCTAssertFalse(remote.contains("new KeyboardEvent"))
        XCTAssertTrue(remote.contains("send(_ authorization: MissionRemoteSend)"))
        let sender = try String(contentsOf: sources.appendingPathComponent("CommandCentre/OrchestratorSender.swift"), encoding: .utf8)
        XCTAssertEqual(sender.components(separatedBy: "new KeyboardEvent(").count - 1, 1)
        XCTAssertEqual(sender.components(separatedBy: ".click()").count - 1, 1)
        XCTAssertEqual(AcceptJournal.Kind.allCases, [.accept, .remove])
        XCTAssertEqual(sender.components(separatedBy: "enqueue(").count - 1, 2) // Accept plus the private implementation
        XCTAssertTrue(sender.contains("enqueue(action.context, itemID: action.requestID, hash: action.hash)"))
        XCTAssertEqual(sender.components(separatedBy: "Self.sendAccepted(").count - 1, 1)
        XCTAssertEqual(sender.components(separatedBy: "await performSubmission(").count - 1, 3)
        XCTAssertEqual(sender.components(separatedBy: "await send(text:").count - 1, 2)
        XCTAssertTrue(sender.contains("static func sendRemoved("))
        XCTAssertTrue(sender.contains("kind: \"remove\""))
        let chat = try String(contentsOf: sources.appendingPathComponent("CommandCentre/ChiefOfStaffPanel.swift"), encoding: .utf8)
        XCTAssertTrue(chat.contains("OrchestratorComposer.insertion(context)"))
        XCTAssertFalse(chat.contains("sendAccepted("))
    }
}

@MainActor
final class OrchestratorPageInputTests: XCTestCase {
    private func requireWebKitHelpers() throws {
        guard ProcessInfo.processInfo.environment["PULSAR_WEBKIT_TESTS"] == "1" else {
            throw XCTSkip("Opt in with PULSAR_WEBKIT_TESTS=1 outside the restricted build sandbox; WebKit helper processes need macOS service access.")
        }
    }

    /// WebKit's actual contenteditable/input path, in a mounted non-key off-screen window.
    func testChatInsertsAndAcceptAndRemoveEachSendOnceOffscreen() async throws {
        try requireWebKitHelpers()
        for editor in ["<div class='ProseMirror' contenteditable='true' role='textbox'></div>", "<textarea></textarea>"] {
            for kind in ["accept", "remove"] {
                let webView = try await fixture(editor: editor)
                let context = SessionContext(id: "local_fixture", title: "Fixture", ask: "A full ask\nwith a second line", suggestedReply: "Do the proposed action")
                let chat = try await webView.evaluateJavaScript(OrchestratorComposer.insertion(context.block())) as? String
                XCTAssertEqual(chat, "inserted")
                let chatSends = try await webView.evaluateJavaScript("window.sends") as? Int
                XCTAssertEqual(chatSends, 0)
                _ = try await webView.evaluateJavaScript(OrchestratorComposer.clear(context.block()))
                let text = kind == "accept" ? OrchestratorSender.acceptedText(context, nonce: "fixture1")
                    : OrchestratorSender.removedText([.init(sessionId: context.id, title: context.title, requestedAt: 0)], nonce: "fixture1")
                let result = await OrchestratorSender.performSubmission(text: text, kind: kind,
                    evaluate: { try await webView.evaluateJavaScript($0) ?? NSNull() }, beforeDispatch: {})
                XCTAssertEqual(result, .confirmed)
                let sends = try await webView.evaluateJavaScript("window.sends") as? Int
                let empty = try await webView.evaluateJavaScript("!(e.value ?? e.innerText).trim()") as? Bool
                let readback = try await webView.evaluateJavaScript(OrchestratorComposer.confirmation(text)) as? Bool
                XCTAssertEqual(sends, 1)
                XCTAssertEqual(empty, true)
                XCTAssertEqual(readback, true)
                XCTAssertFalse(fixtureWindow?.isKeyWindow ?? true)
            }
        }
    }

    private var fixtureWindow: NSWindow?
    private func fixture(editor: String = "<div class='ProseMirror' contenteditable='true' role='textbox'></div>", mode: String = "success") async throws -> WKWebView {
        let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: config)
        fixtureWindow = OffscreenTestWindow(contentRect: NSRect(x: -2000, y: -2000, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        fixtureWindow?.contentView = webView
        webView.loadHTMLString("""
            <!doctype html><html><body><main><form>\(editor)<button type="submit" disabled>Send</button></form></main>
            <script>
            window.sends = 0; window.clicks = 0; window.inputs = 0;
            const e = document.querySelector('[contenteditable], textarea');
            const button = document.querySelector('button');
            e.addEventListener('input', () => {
                window.inputs++;
                setTimeout(() => { button.disabled = \(mode == "disabled" ? "true" : "false"); }, 150);
            });
            document.querySelector('form').addEventListener('submit', event => {
                event.preventDefault(); window.clicks++;
                if ('\(mode)' === 'retained' || ('\(mode)' === 'retry' && window.clicks === 1)) return;
                window.sends++;
                if ('\(mode)' !== 'no-readback') {
                    const message = document.createElement('div');
                    message.dataset.testid = 'user-message'; message.textContent = e.value ?? e.innerText;
                    document.body.appendChild(message);
                }
                if (e.tagName === 'TEXTAREA') e.value = ''; else e.textContent = '';
            });
            </script></body></html>
            """, baseURL: nil)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if !webView.isLoading, (try? await webView.evaluateJavaScript("typeof e !== 'undefined'")) as? Bool == true { return webView }
            try await SafeSleep.sleep( .milliseconds(20))
        }
        XCTFail("Fixture failed to load")
        return webView
    }

    func testRetainedComposerRetriesOnceAndClearsOnFailure() async throws {
        try requireWebKitHelpers()
        for kind in ["accept", "remove"] {
            for mode in ["retained", "disabled", "no-readback", "retry"] {
                let webView = try await fixture(mode: mode)
                let text = "Fixture (via: one-click \(kind)) [pulsar:fixture-\(mode)]"
                let result = await OrchestratorSender.performSubmission(text: text, kind: kind,
                    evaluate: { try await webView.evaluateJavaScript($0) ?? NSNull() }, beforeDispatch: {})
                XCTAssertEqual(result, mode == "retry" ? .confirmed : mode == "disabled" ? .notAttempted : .unknown)
                let empty = try await webView.evaluateJavaScript("!(e.value ?? e.innerText).trim()") as? Bool
                let clicks = try await webView.evaluateJavaScript("window.clicks") as? Int
                XCTAssertEqual(empty, true)
                XCTAssertEqual(clicks, mode == "disabled" ? 0 : mode == "no-readback" ? 1 : 2)
            }
        }
    }

    func testRemoveWebKitFailureClearsComposerAndUsesQueueFallback() async throws {
        try requireWebKitHelpers()
        let webView = try await fixture(mode: "retained")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = root.appendingPathComponent("queue.json")
        let activity = ActionActivity(url: root.appendingPathComponent("activity.json"))
        var deliveries = 0
        let store = AgentMapStore(clearedURL: root.appendingPathComponent("cleared.json"), markDoneURL: queue,
            removalDelay: { _ in }, removalDeliver: { requests in
                deliveries += 1
                return await OrchestratorSender.performSubmission(text: OrchestratorSender.removedText(requests, nonce: "failure"), kind: "remove",
                    evaluate: { try await webView.evaluateJavaScript($0) ?? NSNull() }, beforeDispatch: {})
            }, activity: activity)
        let node = AgentNode(id: "local_fixture", title: "Fixture", depth: 0, role: .program, region: nil,
            state: .idle, detail: "", openPRs: 0, lastActivityAt: 100, children: [])
        store.apply(AgentMapSnapshot(workloadNodes: [node], tuckSessions: [.init(id: node.id, state: .idle, activity: 100)]))
        store.remove(node.id)
        let deadline = Date().addingTimeInterval(8)
        while activity.entries.last?.outcome != "Removed locally · queued for Orchestrator" && Date() < deadline {
            try await SafeSleep.sleep( .milliseconds(20))
        }
        XCTAssertEqual(deliveries, 1)
        XCTAssertEqual(activity.entries.last?.outcome, "Removed locally · queued for Orchestrator")
        let empty = try await webView.evaluateJavaScript("!(e.value ?? e.innerText).trim()") as? Bool
        XCTAssertEqual(empty, true)
        XCTAssertEqual(try JSONDecoder().decode([MarkDoneQueue.Request].self, from: Data(contentsOf: queue)).map(\.sessionId), [node.id])
    }

    func testConfirmationRejectsComposerAndAssistantEcho() async throws {
        try requireWebKitHelpers()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: config)
        let marker = "(via: one-click accept) [pulsar:fixture1]"
        webView.loadHTMLString("""
            <div contenteditable="true">\(marker)</div>
            <div data-message-author-role="assistant">\(marker)</div>
            <div data-testid="user-message">A different message</div>
            """, baseURL: nil)
        let deadline = Date().addingTimeInterval(5)
        while webView.isLoading && Date() < deadline { try await SafeSleep.sleep( .milliseconds(20)) }
        let confirmed = try await webView.evaluateJavaScript(OrchestratorComposer.confirmation(marker)) as? Bool
        XCTAssertEqual(confirmed, false)
    }
}

final class FourPolishTests: XCTestCase {
    func testPluralLabels() {
        for word in ["session", "request", "run", "item", "new item"] {
            XCTAssertEqual(plural(0, word), "0 " + word + "s")
            XCTAssertEqual(plural(1, word), "1 " + word)
            XCTAssertEqual(plural(2, word), "2 " + word + "s")
        }
        XCTAssertEqual(plural(1, "active", "active"), "1 active")
        XCTAssertEqual(plural(3, "active", "active"), "3 active")
        XCTAssertEqual(plural(2, "person", "people"), "2 people")
    }

    func testStripQuietActiveAndSpeakingStates() {
        XCTAssertEqual(AgentBarStatus.label(activeCount: 0, speakingDrone: nil), "Quiet")
        XCTAssertEqual(AgentBarStatus.label(activeCount: 1, speakingDrone: nil), "1 active")
        XCTAssertEqual(AgentBarStatus.label(activeCount: 3, speakingDrone: nil), "3 active")
        for active in [0, 1, 3] {
            XCTAssertEqual(AgentBarStatus.label(activeCount: active, speakingDrone: "Voyager"), "Voyager")
        }
    }

    @MainActor
    func testRunningCountUsesWorkloadAndCommandCentreScope() throws {
        let fixture = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "3"]))
        let tucked: (String) -> Bool = { $0 == "fixture-1" }
        let running = fixture.runningSessions(tucked: tucked)
        XCTAssertEqual(running.count, fixture.activeScope(tucked: tucked).filter { $0.state == .running }.count)
        XCTAssertEqual(AgentBarStatus.label(activeCount: running.count, speakingDrone: nil), "2 active")
    }

    func testMapUsesReadableListWhenGraphCannotFitAllIdentities() {
        for size in [CGSize(width: 320, height: 700), CGSize(width: 670, height: 700), CGSize(width: 900, height: 300)] {
            XCTAssertTrue(CommandCentreCardLayout.requiresList(size: size, visible: 3, total: 3))
        }
        let size = CGSize(width: 1200, height: 800)
        XCTAssertFalse(CommandCentreCardLayout.requiresList(size: size, visible: 3, total: 3))
        XCTAssertTrue(CommandCentreCardLayout.requiresList(size: size, visible: 6, total: 8))
        XCTAssertTrue(CommandCentreCardLayout.requiresList(size: size, visible: 3, total: 3, unmappedChildren: 1))
        XCTAssertTrue(CommandCentreCardLayout.requiresList(size: size, visible: 3, total: 3, longNames: true))
    }

    func testCommandCentreCardsStayInsideAndNeverOverlapAtSplitWindowWidths() {
        for window: CGFloat in [1280, 1440, 1920] {
            for width in [window, window * 0.5, (window - DesignTokens.Layout.dividerHitArea) * 0.5] {
                for height: CGFloat in [500, 600, 800] {
                    for count in [1, 3, 8, 12] {
                        let size = CGSize(width: width, height: height)
                        let targets = (0..<count).map { SessionSource(id: "test-\($0)") }
                        let geometry = CommandCentreGeometry(size: size, targets: targets, hops: [])
                        let layout = CommandCentreCardLayout(size: size, count: count)
                        XCTAssertGreaterThanOrEqual(layout.cardSize.width, 216)
                        XCTAssertEqual(layout.cardSize.height, 132)
                        XCTAssertLessThanOrEqual(layout.frames.count, count) // Dense layouts expose overflow through List.
                        XCTAssertFalse(layout.frames.isEmpty)
                        XCTAssertEqual(geometry.points.count, layout.frames.count)
                        XCTAssertEqual(geometry.centre.x, width / 2, accuracy: 1)
                        XCTAssertEqual(geometry.centre.y, height / 2, accuracy: 1)
                        for (index, box) in layout.frames.enumerated() {
                            XCTAssertEqual(box.width, geometry.cardWidth)
                            XCTAssertEqual(box.height, geometry.cardHeight)
                            XCTAssertEqual(box.midX, geometry.points[index].x)
                            XCTAssertEqual(box.midY, geometry.points[index].y)
                            XCTAssertGreaterThanOrEqual(box.minX, 16)
                            XCTAssertGreaterThanOrEqual(box.minY, 16)
                            XCTAssertLessThanOrEqual(box.maxX, size.width - 16)
                            XCTAssertLessThanOrEqual(box.maxY, size.height - 16)
                            XCTAssertLessThanOrEqual(box.maxY, size.height - CommandCentreCardLayout.footerInset)
                            for other in layout.frames.prefix(index) { XCTAssertFalse(box.insetBy(dx: -12, dy: -12).intersects(other), "\(width) / \(count)") }
                        }
                        for box in layout.frames {
                            let nearest = hypot(max(0, abs(box.midX - layout.centre.x) - box.width / 2),
                                                max(0, abs(box.midY - layout.centre.y) - box.height / 2))
                            XCTAssertGreaterThan(nearest, layout.radius + CommandCentreCardLayout.ringLineWidth / 2)
                            for keepOut in geometry.keepOuts { XCTAssertFalse(box.intersects(keepOut)) }
                        }
                        for expanded in [false, true] {
                            let control = CommandCentreCardLayout.controlFrame(size: size, expanded: expanded)
                            XCTAssertTrue(CGRect(origin: .zero, size: size).insetBy(dx: 20, dy: 20).contains(control))
                        }
                        // Both halves of the canvas are used when there is more than one session.
                        if layout.frames.count > 1 {
                            XCTAssertTrue(layout.frames.contains { $0.midX < width / 2 })
                            XCTAssertTrue(layout.frames.contains { $0.midX > width / 2 })
                        }
                    }
                }
            }
        }
    }

    func testBoardColumnsFitAndOverflowOnlyIntoScrollContent() {
        for window: CGFloat in [1280, 1440, 1920] {
            for width in [window, window * 0.5, (window - DesignTokens.Layout.dividerHitArea) * 0.5] {
                for count in 1...7 {
                    let layout = WorkloadBoardLayout(width: width, columnCount: count)
                    XCTAssertGreaterThanOrEqual(layout.columnWidth, 280)
                    XCTAssertLessThanOrEqual(layout.columnWidth, 360)
                    for box in layout.frames.prefix(layout.visibleCount) {
                        XCTAssertGreaterThanOrEqual(box.minX, 20)
                        XCTAssertLessThanOrEqual(box.maxX, width - 20)
                    }
                    for index in layout.frames.indices.dropFirst() {
                        XCTAssertEqual(layout.frames[index].minX - layout.frames[index - 1].maxX, 16)
                    }
                    // Every column can be brought fully into view by snapping to its leading edge.
                    for box in layout.frames {
                        let snapped = box.offsetBy(dx: -(box.minX - 20), dy: 0)
                        XCTAssertGreaterThanOrEqual(snapped.minX, 20)
                        XCTAssertLessThanOrEqual(snapped.maxX, width - 20)
                    }
                }
            }
        }
    }

    func testCommandCentreFixtureIsOptInAndUsesPublicScreenshotLabels() throws {
        XCTAssertNil(CommandCentreFixture.snapshot(environment: [:]))
        XCTAssertNil(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "invalid"]))
        XCTAssertNil(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "-1"]))
        let fixture = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "8"]))
        XCTAssertEqual(fixture.requestNodes.map(\.title), (1...8).map { "Session \($0)" })
        XCTAssertTrue(fixture.requestNodes.allSatisfy { $0.state == .running && $0.statusDetail == "Working" })
        XCTAssertEqual(CommandCentreFixture.snapshot(environment: ["PULSAR_MAP_FIXTURE": "0"])?.requestNodes.count, 0)
    }
}


final class CommandCentreMarkTests: XCTestCase {
    @MainActor
    func testCommandCentreNeverResolvesToDronePortrait() {
        for category in ["Command Centre", "command-centre", "command_centre", "commandCentre", " COMMAND CENTRE "] {
            XCTAssertEqual(SeatMarkIdentity(category: category), .commandCentre)
            XCTAssertNil(SeatMarkIdentity(category: category).portraitCategory)
            XCTAssertNil(DroneFace.portraitResourceName(for: category), category)
        }
        XCTAssertEqual(DroneFace.portraitResourceName(for: "Orchestrator"), "pulsar-mouth-0")
        XCTAssertEqual(DroneFace.portraitResourceName(for: "pulsar"), "pulsar-mouth-0")
        XCTAssertEqual(DroneFace.portraitResourceName(for: "atlas"), "atlas-mouth-0")
    }

    /// Keep all seat surfaces on the shared neutral view, including the generic portrait fallback.
    func testSeatSurfacesUseSharedNeutralMark() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/CommandCentre")
        let map = try String(contentsOf: sources.appendingPathComponent("CommandCentreConstellation.swift"), encoding: .utf8)
        let shell = try String(contentsOf: sources.appendingPathComponent("CommandCentreView.swift"), encoding: .utf8)
        let strip = try String(contentsOf: sources.appendingPathComponent("AgentBar.swift"), encoding: .utf8)
        XCTAssertTrue(map.contains("LiveMapView(flow: snapshot"))
        let scene = try String(contentsOf: sources.appendingPathComponent("LiveMapScene.swift"), encoding: .utf8)
        XCTAssertTrue(scene.contains("AgentPresentation.shared.personasEnabled ? \"Pulsar Orchestrator\""))
        // The core has no autonomous rotation/animation; finite traffic owns the clock.
        let renderer = try String(contentsOf: sources.appendingPathComponent("LiveMapRenderer.swift"), encoding: .utf8)
        XCTAssertFalse(renderer.contains("repeatForever"))
        XCTAssertFalse(renderer.contains("context.rotate"))
        XCTAssertFalse(map.contains("\"atlas\""))
        let toolbar = try String(contentsOf: sources.appendingPathComponent("ModuleToolbar.swift"), encoding: .utf8)
        XCTAssertTrue(toolbar.contains("BrandMark(size: Self.markCanvasSize)"))
        XCTAssertTrue(toolbar.contains("PulsarToolbarTitle()"))
        let chips = try XCTUnwrap(shell.range(of: "struct AgentChips: View"))
        XCTAssertTrue(shell[chips.lowerBound...].contains("CommandCentreMark(size: DesignTokens.Layout.inlineIcon)"))
        XCTAssertTrue(strip.contains("CastStageView(viewModel: viewModel"))
        let face = try String(contentsOf: sources.deletingLastPathComponent().appendingPathComponent("Views/Shared/FaceView.swift"), encoding: .utf8)
        XCTAssertTrue(face.contains("CommandCentreMark(size: size, animated: animated)"))
        for source in [shell, strip] {
            XCTAssertTrue(source.contains("== .commandCentre"))
        }
    }
}
