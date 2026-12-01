import AppKit
import QuartzCore
import Sparkle
import SwiftUI
import WebKit
import XCTest
@testable import Pulsar

/// Run with scripts/ui-snapshots.sh <output directory>. Nothing is launched or installed.
/// All UI is the shipping SwiftUI/AppKit hierarchy, mounted only in OffscreenTestWindow.
@MainActor
final class UISnapshotHarness: XCTestCase {
    private struct Entry {
        let name: String
        let surface: String
        let window: CGSize
        let pixels: CGSize
        let appearance: String
        let fixture: String
        let bytes: Int
    }
    private var entries: [Entry] = []
    private var omitted: [String] = []
    private var completedMatrix = false
    private var checkedWebViews = Set<ObjectIdentifier>()
    private var destination = URL(fileURLWithPath: "/tmp")
    private var dark = false
    private let sizes = [CGSize(width: 1440, height: 900), CGSize(width: 1280, height: 800)]
    private var defaults: UserDefaults { UISnapshotMode.defaults }
    private var appearance: String { dark ? "dark" : "light" }

    func testAllSurfaces() async throws {
        if ProcessInfo.processInfo.environment["PULSAR_UI_SNAPSHOT_SURFACE"] == "map" { throw XCTSkip("Map-only native review requested") }
        guard let path = ProcessInfo.processInfo.environment["PULSAR_UI_SNAPSHOTS"], !path.isEmpty else {
            throw XCTSkip("Set PULSAR_UI_SNAPSHOTS=<output dir> to render fixture-only UI screenshots.")
        }
        destination = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("visual", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try clearPreviousRun()
        defer { try? writeIndex() }
        try FileManager.default.createDirectory(at: UISnapshotMode.isolatedHome, withIntermediateDirectories: true)
        defer {
            LiveSessionStore.shared.installUISnapshot(LiveSessionsSnapshot())
            defaults.removePersistentDomain(forName: "Pulsar.UISnapshots.\(ProcessInfo.processInfo.processIdentifier)")
            try? FileManager.default.removeItem(at: UISnapshotMode.isolatedHome)
        }
        let infoURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        PulsarAppInfo.snapshotMetadata = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), format: nil) as? [String: Any])
        PulsarAppInfo.snapshotMetadata["NSHumanReadableCopyright"] = "© 2026 Pulsar contributors. Forked from speak (MIT)."
        _ = NSApplication.shared
        NSAnimationContext.current.duration = 0
        defaults.set(true, forKey: "agentBar.expanded")
        defaults.set(300.0, forKey: "agentBar.width")
        defaults.set(true, forKey: "onboarding.complete")
        defaults.set(true, forKey: "orchestrator.sidebarHintDismissed")
        defaults.set(0.5, forKey: "commandCentre.slackRatio")
        SetupStatus.snapshotValue = try await FakeCLIRunner(connected: true).readStatus()
        let updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil).updater
        let vm = DashboardViewModel()
        vm.connectionStatus = .connected
        ClaudeConnection.shared.accept(ClaudeCLIStatus(loggedIn: true, verifiedAt: Date()))
        vm.settings = try JSONDecoder().decode(DaemonSettings.self, from: Data("{\"voices\":\"all\",\"muted\":false,\"expletives_enabled\":false}".utf8))
        let slack = SlackWebModel()
        let setup = SetupModel()

        for isDark in [false, true] {
            dark = isDark
            for size in sizes {
                seedSpeech(vm)
                for tab in CommandCentreView.Tab.allCases {
                    let store = try makeStore(fixture: "3", missions: true)
                    defaults.set(tab == .chief, forKey: "commandCentre.showSlack")
                    let window = try await mount(CommandCentreView(store: store, slack: slack, setup: setup,
                        viewModel: vm, initialTab: tab), size: size, titled: true)
                    try await capture(window, surface: slug(tab.rawValue), size: size,
                        fixture: tab == .chief ? "live-nested + six timed lines + speaking; local Claude/Slack HTML" : "CC=3 + mixed asks (waiting/active/prioritised/done)")
                    dispose(window)
                }
                for fixture in ["1", "8x3"] {
                    let store = try makeStore(fixture: fixture)
                    defaults.set(false, forKey: "commandCentre.showSlack")
                    let window = try await mount(CommandCentreView(store: store, slack: slack, setup: setup,
                        viewModel: vm, initialTab: .commandCentre), size: size, titled: true)
                    try await capture(window, surface: "command-centre-\(fixture)", size: size, fixture: "PULSAR_CC_FIXTURE=\(fixture) via CommandCentreFixture")
                    dispose(window)
                }
                let store = try makeStore(fixture: "3", missions: true)
                let presentation = WorkloadPresentation()
                let mission = try XCTUnwrap(store.missions.cards(.waiting).first)
                presentation.open(.mission(mission), in: store.missions.visible.map { .mission($0) })
                let inspector = try await mount(CommandCentreView(store: store, slack: slack, setup: setup,
                    viewModel: vm, initialTab: .programs, presentation: presentation), size: size, titled: true)
                try await capture(inspector, surface: "mission-detail", size: size, fixture: "mixed asks; waiting mission inspector")
                dispose(inspector)

                for tab in [CommandCentreView.Tab.chief, .programs, .commandCentre] {
                    let empty = try makeStore(fixture: "0")
                    vm.playback.recentLines = []
                    vm.playback.isPlaying = false
                    defaults.set(false, forKey: "commandCentre.showSlack")
                    let window = try await mount(CommandCentreView(store: empty, slack: slack, setup: setup,
                        viewModel: vm, initialTab: tab), size: size, titled: true)
                    try await capture(window, surface: "\(slug(tab.rawValue))-empty", size: size,
                        fixture: "no live sessions, no missions, no speech history; local HTML")
                    dispose(window)
                }
            }
            let store = try makeStore(fixture: "3", missions: true)
            seedSpeech(vm)
            let agentSize = CGSize(width: 304, height: 900)
            let agentWindow = try await mount(AgentBar(viewModel: vm, sessions: .shared), size: agentSize)
            try await captureVerticalSegments(agentWindow, surface: "agent-bar-speaking", size: agentSize,
                fixture: "five live rows; two nested levels; six timed lines; speaking envelope without audio")
            dispose(agentWindow)
            let settings = try await mount(CommandCentreSettingsSheet(setup: setup, store: store, slack: slack,
                done: {}, openPulsarTeam: {}, openSlack: {}, installationOptionsExpanded: true),
                size: CGSize(width: 560, height: 680))
            try await captureVerticalSegments(settings, surface: "settings", size: CGSize(width: 560, height: 680),
                fixture: "generic setup; all installation options expanded; no user photo")
            dispose(settings)

            for step in OnboardingStep.allCases {
                defaults.set(step.rawValue, forKey: "onboarding.currentStep")
                defaults.set(false, forKey: "onboarding.welcomed")
                SetupStatus.snapshotValue = try await FakeCLIRunner(connected: false).readStatus()
                defaults.set(false, forKey: "onboarding.complete")
                defaults.set(false, forKey: "onboarding.skipped")
                let view = CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm, initialTab: .chief)
                let size = CGSize(width: 1280, height: 800)
                let window = try await mount(view, size: size, titled: true)
                try await capture(window, surface: "onboarding-\(step.rawValue)-\(slug(step.title))", size: size,
                    fixture: "step \(step.rawValue): \(step.title); fake CLI unavailable; all permissions unset")
                dispose(window)
                if step == .claude {
                    SetupStatus.snapshotValue = try await FakeCLIRunner(connected: true).readStatus()
                    let connected = try await mount(view, size: size, titled: true)
                    try await capture(connected, surface: "onboarding-1-connect-to-claude-connected", size: size,
                        fixture: "Connect to Claude; fake CLI available, desktop found")
                    dispose(connected)
                }
            }
            defaults.set(true, forKey: "onboarding.complete")
            SetupStatus.snapshotValue = try await FakeCLIRunner(connected: true).readStatus()
            for tab in DashboardTab.allCases {
                let size = CGSize(width: 360, height: 540)
                let window = try await mount(PopoverRootView(viewModel: vm, updater: updater, initialTab: tab), size: size)
                try await captureVerticalSegments(window, surface: "menubar-\(slug(tab.rawValue))", size: size,
                    fixture: tab == .roster ? "bundled cast roster" : "generic settings; no history/photo/integrations")
                dispose(window)
            }
            let aboutSize = framedSize(content: CGSize(width: 360, height: 420))
            let about = try await mount(AboutView(), size: aboutSize, titled: true)
            about.title = "About Pulsar"
            try await capture(about, surface: "about", size: aboutSize, fixture: "shipping AboutView; app version/credits; generic copyright")
            dispose(about)
            for label in ["claude", "slack"] {
                let size = CGSize(width: 800, height: 800)
                let view = label == "claude" ? AnyView(ChiefOfStaffPanel(model: .shared)) : AnyView(SlackPanel(model: slack))
                let window = try await mount(view, size: size)
                try await capture(window, surface: "web-\(label)", size: size, fixture: "ephemeral local grey-block page: \(label == "claude" ? "claude.ai content" : "Slack content")")
                dispose(window)
                let popupSize = framedSize(content: CGSize(width: 480, height: 640))
                let web = label == "claude" ? try XCTUnwrap(ChiefOfStaffWebModel.shared.webView) : slack.webView
                let popup = try await mount(WebSignInSheet(webView: web, close: {}), size: popupSize, titled: true)
                try await capture(popup, surface: "web-\(label)-sign-in-sheet", size: popupSize,
                    fixture: "shipping native Close header; ephemeral neutral local HTML")
                dispose(popup)
                let setupSize = CGSize(width: DesignTokens.Layout.setupWidth, height: DesignTokens.Layout.minimumWindow)
                let setupPanel = try await mount(SetupWebPanelSheet(selected: label == "claude" ? .team : .slack,
                    slack: slack, back: {}), size: setupSize)
                try await capture(setupPanel, surface: "settings-web-\(label)", size: setupSize,
                    fixture: "shipping Back to setup sheet; ephemeral neutral local HTML")
                dispose(setupPanel)
            }
        }
        completedMatrix = true
        XCTAssertEqual(Set(entries.map(\.name)).count, entries.count, "Every capture must have a unique filename")
        XCTAssertGreaterThan(entries.count + omitted.count, 70, "Guard against accidentally dropping the surface matrix")
        try writeIndex()
        print("UI_SNAPSHOTS: \(entries.count) PNGs at \(destination.path)")
        for entry in entries { print("UI_SNAPSHOT \(entry.name) \(entry.bytes) bytes") }
    }

    /// Native assembled-module capture remains available when the host cannot start
    /// WebKit helpers. Web modules are explicitly hidden; no replacement HTML is drawn.
    func testNativeModuleWorkspace() async throws {
        if ProcessInfo.processInfo.environment["PULSAR_UI_SNAPSHOT_SURFACE"] == "map" { throw XCTSkip("Map-only native review requested") }
        guard let path = ProcessInfo.processInfo.environment["PULSAR_UI_SNAPSHOTS"], !path.isEmpty else {
            throw XCTSkip("Set PULSAR_UI_SNAPSHOTS to capture the assembled native modules")
        }
        destination = URL(fileURLWithPath: path).appendingPathComponent("native-modules")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: UISnapshotMode.isolatedHome, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: "Pulsar.UISnapshots.\(ProcessInfo.processInfo.processIdentifier)")
            try? FileManager.default.removeItem(at: UISnapshotMode.isolatedHome)
        }
        _ = NSApplication.shared
        defaults.set(true, forKey: "onboarding.complete")
        defaults.set(true, forKey: "orchestrator.sidebarHintDismissed")
        SetupStatus.snapshotValue = try await FakeCLIRunner(connected: true).readStatus()
        ClaudeConnection.shared.accept(ClaudeCLIStatus(loggedIn: true, verifiedAt: Date()))
        let inboxHome = await AnswerInbox.shared.outbox.home
        guard inboxHome.resolvingSymlinksInPath() == UISnapshotMode.isolatedHome.resolvingSymlinksInPath() else {
            XCTFail("Snapshot inbox must use the isolated fixture home"); return
        }
        let inboxDirectory = inboxHome.appendingPathComponent(".claude/pulsar")
        try FileManager.default.createDirectory(at: inboxDirectory, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date())
        let ask = InboxAsk(id: "sample-ui-question", version: 1, mission: "Sample mission", question: "Which sample palette should we use?",
            kind: .decision, options: ["Use ocean", "Use forest"], target: .init(session_local_id: "fixture-0"), waiting_on: "user",
            since: stamp, state: .open, updatedAt: stamp)
        try JSONEncoder().encode(InboxDocument(schema: 2, updatedAt: stamp, asks: [ask]))
            .write(to: inboxDirectory.appendingPathComponent("asks.json"))
        await AnswerInbox.shared.refresh()
        guard AnswerInbox.shared.snapshot.asks.map(\.id) == [ask.id] else {
            XCTFail("Only the declared public inbox fixture may be rendered"); return
        }
        let sent = await AnswerInbox.shared.send(ask, kind: .answer, answer: ask.options[0])
        XCTAssertFalse(sent, "Snapshot clicks must never send a real answer")
        XCTAssertFalse(FileManager.default.fileExists(atPath: inboxDirectory.appendingPathComponent("outbox").path))
        AnswerInbox.shared.actionError = nil
        let vm = DashboardViewModel()
        vm.playback.recentLines = [.init(category: "pulsar", text: "The sample layout is ready.")]
        let store = try makeStore(fixture: "3", missions: true)
        let slack = SlackWebModel(), setup = SetupModel()
        let modules = ModuleLayoutStore.shared
        for isDark in [false, true] {
            dark = isDark
            modules.apply(.default); modules.hide(.chat); modules.hide(.slack)
            let size = CGSize(width: 1280, height: 800)
            let window = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm), size: size, titled: true)
            try await capture(window, surface: "modules-native-default", size: size, fixture: "Default; web modules explicitly hidden; native Missions + map")
            modules.toggleCollapse(.cast)
            try await settle(window)
            try await capture(window, surface: "modules-native-cast", size: size, fixture: "Cast + transcript opened in its existing column")
            modules.expand(.map)
            try await settle(window)
            let workspace = try XCTUnwrap(descendants(window.contentView!).compactMap { $0 as? ModuleWorkspaceView }.first)
            XCTAssertEqual(workspace.modules[.map]?.frame, workspace.bounds.insetBy(dx: 8, dy: 8))
            try await capture(window, surface: "modules-native-expanded-map", size: size, fixture: "Same retained native map expanded")
            modules.expand(nil)
            dispose(window)
            let updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil).updater
            let settingsSize = CGSize(width: 620, height: 680)
            let settings = try await mount(SettingsView(viewModel: vm, updater: updater, store: store), size: settingsSize)
            try await capture(settings, surface: "settings-native-general", size: settingsSize, fixture: "Single Settings content; generic connected fixture")
            dispose(settings)
        }
        XCTAssertEqual(entries.count, 8)
        print("NATIVE_MODULE_SNAPSHOTS: \(entries.count) at \(destination.path)")
    }

    /// Map review matrix does not need WebKit services or any real accounts.
    func testLiveMapNativeProof() async throws {
        guard let path = ProcessInfo.processInfo.environment["PULSAR_UI_SNAPSHOTS"], !path.isEmpty else {
            throw XCTSkip("Set PULSAR_UI_SNAPSHOTS to render map review fixtures")
        }
        let before = ProcessInfo.processInfo.environment["PULSAR_MAP_REVIEW_BEFORE"] == "1"
        destination = URL(fileURLWithPath: path).appendingPathComponent("live-map")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        _ = NSApplication.shared
        ClaudeConnection.shared.accept(ClaudeCLIStatus(loggedIn: true, verifiedAt: Date()))
        defer { LiveSessionStore.shared.installUISnapshot(.init()) }
        for isDark in [false, true] {
            dark = isDark
            for fixture in ["1", "3", "8x3"] {
                let store = try makeStore(fixture: fixture, missions: fixture == "3")
                var seed = LiveSessionStore.shared.snapshot
                if !seed.sessions.isEmpty { seed.sessions[0].state = .waiting_on_user; seed.sessions[0].status = "Ready for your review" }
                LiveSessionStore.shared.installUISnapshot(seed)
                let flow = await CommandCentreFixture.flow(store.snapshot, environment: [:])
                for size in [CGSize(width: 1280, height: 800), CGSize(width: 280, height: 480)] {
                    let content: AnyView
                    if before {
                        content = AnyView(LiveMapBaselineFixture(snapshot: LiveSessionStore.shared.snapshot.applying(to: flow), metadata: store.snapshot, visible: false))
                    } else {
                        content = AnyView(LiveMapView(flow: flow, metadata: store.snapshot, missions: store.missions, visible: false, open: { _ in }))
                    }
                    let window = try await mount(content, size: size)
                    try await capture(window, surface: "map-\(fixture)", size: size, fixture: "PULSAR_CC_FIXTURE=\(fixture); \(before ? "frozen pre-lane renderer" : "shipping Canvas renderer"); native; no WebKit")
                    if !before && fixture == "3" && size.width == 1280 {
                        let input = try XCTUnwrap(descendants(window.contentView!).compactMap { $0 as? LiveMapInput.InputView }.first)
                        func press(_ code: UInt16, text: String) throws {
                            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
                            XCTAssertTrue(input.input?.key(event) == true)
                        }
                        try press(48, text: "\t"); try press(48, text: "\t"); try press(36, text: "\r")
                        try await settle(window)
                        try await capture(window, surface: "map-3-detail", size: size, fixture: "Tab twice + Enter; one inline detail; shared status sentence")
                        try press(53, text: "")
                    }
                    dispose(window)
                }
            }
        }
        XCTAssertEqual(entries.count, before ? 12 : 14)
        let phase = before ? "Before — frozen pre-lane renderer" : "After — shipping Canvas renderer"
        let inventory = entries.map { "| [\($0.name)](\($0.name)) | \($0.appearance) | \(Int($0.window.width)) × \(Int($0.window.height)) | \($0.fixture) |" }.joined(separator: "\n")
        let index = "# Live map review\n\n\(phase). \(entries.count) PNGs captured successfully by `UISnapshotHarness.testLiveMapNativeProof` in release configuration.\n\nNative views only; transparent OffscreenTestWindow; public fixtures; no WebKit, real accounts, network or speech.\n\n| File | Appearance | Viewport | Fixture |\n|---|---|---|---|\n" + inventory + "\n"
        try index.write(to: destination.appendingPathComponent("INDEX.md"), atomically: true, encoding: .utf8)
        print("LIVE_MAP_REVIEW: \(entries.count) at \(destination.path)")
    }

    /// Same shipping Canvas and transforms, frozen before edits and rerun after them.
    func testLiveMapZoomAcceptanceProof() async throws {
        guard let path = ProcessInfo.processInfo.environment["PULSAR_UI_SNAPSHOTS"], !path.isEmpty else {
            throw XCTSkip("Set PULSAR_UI_SNAPSHOTS for the zoom matrix")
        }
        destination = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        _ = NSApplication.shared
        defer { LiveSessionStore.shared.installUISnapshot(.init()) }
        let store = try makeStore(fixture: "3x5")
        let flow = await CommandCentreFixture.flow(store.snapshot, environment: [:])
        let rows = LiveMapGraph.rows(flow: flow, live: LiveSessionStore.shared.snapshot, missions: .init())
        let scene = LiveMapScene(rows: rows), size = CGSize(width: 1280, height: 800)
        let values = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let images = Dictionary(uniqueKeysWithValues: DroneRegistry.drones.compactMap { drone in
            SharedFaceImageCache.shared.image(named: drone.portraitAsset).map { (drone.category, Image(nsImage: $0)) }
        })
        let fit = LiveMapTransform.fit(scene.bounds, in: CGRect(origin: .zero, size: size))
        let anchor = scene.nodes.first { $0.id == "fixture-0" }!.centre
        for isDark in [false, true] {
            dark = isDark
            for (index, zoom) in [CGFloat(0.5), 1.5, 3].enumerated() {
                var transform = fit
                transform.zoom(zoom, at: fit.screen(anchor), fitScale: fit.scale)
                let window = try await mount(Canvas { context, dimensions in
                    LiveMapRenderer(scene: scene, rows: values, portraits: images, transform: transform,
                        selected: nil, focused: nil, stale: false, waiting: [], now: Date(), time: 0,
                        animate: false, speaking: nil, amplitude: 0, zoom: zoom).draw(context: &context, size: dimensions)
                }.background(DesignTokens.surfaceAlt), size: size)
                let surface = "map-zoom-\(index + 1)"
                try await capture(window, surface: surface, size: size, fixture: "3 sessions × 5 agents; zoom=\(zoom) × Fit; anchored on Session 1")
                let source = destination.appendingPathComponent("\(surface)-\(appearance)-1280.png")
                let target = destination.appendingPathComponent("\(surface)-\(appearance).png")
                if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
                try FileManager.default.moveItem(at: source, to: target)
                dispose(window)
            }
        }
        XCTAssertEqual(entries.count, 6)
    }

    func testLiveMapRenderedFrameTimes() async throws {
        guard let path = ProcessInfo.processInfo.environment["PULSAR_UI_SNAPSHOTS"], !path.isEmpty else { throw XCTSkip("Map rendering benchmark accompanies the review captures") }
        if ProcessInfo.processInfo.environment["PULSAR_MAP_REVIEW_BEFORE"] == "1" { throw XCTSkip("Performance gate measures the shipping renderer") }
        let now = Date()
        let rows = (0..<200).map { index in
            LiveSession(id: "frame-\(index)", parentId: index % 4 == 0 ? nil : "frame-\(index - index % 4)",
                title: "Review sample \(index)", state: .tool, status: "Checking the sample layout", startedAt: now, lastActivityAt: now, live: true)
        }
        let scene = LiveMapScene(rows: rows), size = CGSize(width: 1280, height: 800)
        let values = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let images = Dictionary(uniqueKeysWithValues: DroneRegistry.drones.compactMap { drone in
            SharedFaceImageCache.shared.image(named: drone.portraitAsset).map { (drone.category, Image(nsImage: $0)) }
        })
        var transform = LiveMapTransform.fit(scene.bounds, in: CGRect(origin: .zero, size: size))
        func content() -> some View {
            Canvas { context, dimensions in
                LiveMapRenderer(scene: scene, rows: values, portraits: images, transform: transform,
                    selected: nil, focused: nil, stale: false, waiting: [], now: now, time: now.timeIntervalSince1970,
                    animate: false, speaking: nil, amplitude: 0).draw(context: &context, size: dimensions)
            }.background(DesignTokens.surfaceAlt)
        }
        let host = NSHostingView(rootView: AnyView(content()))
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; window.orderFrontRegardless()
        defer { dispose(window) }
        try await settle(window)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        var times: [Double] = []
        for _ in 0..<60 {
            let start = CACurrentMediaTime()
            transform.pan(CGSize(width: 2, height: 1))
            host.rootView = AnyView(content())
            try await SafeSleep.sleep(.milliseconds(1)) // let the SwiftUI transaction commit before readback
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            host.cacheDisplay(in: host.bounds, to: bitmap)
            times.append((CACurrentMediaTime() - start) * 1000)
        }
        times.sort()
        let p95 = times[Int(Double(times.count - 1) * 0.95)]
        let report = "LIVE_MAP_RENDER nodes=200 frames=60 mean_ms=\(times.reduce(0,+) / Double(times.count)) p95_ms=\(p95) max_ms=\(times.last!) budget_ms=16.67; offscreen Canvas update + raster readback\n"
        print(report)
        let directory = URL(fileURLWithPath: path).appendingPathComponent("live-map")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try report.write(to: directory.appendingPathComponent("frame-times.txt"), atomically: true, encoding: .utf8)
        XCTAssertLessThan(p95, 16.67, "200-node rendered fixture must meet the 60 fps CPU frame budget")
    }

    /// This branch has Connect to Claude, not a separate CLI connection wizard.
    /// The fake runner supplies the result of the CLI probe; no Process is launched.
    private struct FakeCLIRunner {
        let connected: Bool
        func readStatus() async throws -> SetupStatus {
            await SetupStatus.read(home: UISnapshotMode.isolatedHome,
                claudeAppFound: connected, claudeCLIFound: run(["--version"]) == 0,
                pluginInstalled: { false }, pluginAvailable: { true },
                notifications: { .notDetermined }, microphone: { false }, team: { false }, slack: { false })
        }
        func run(_ arguments: [String]) -> Int32 { connected ? 0 : 127 }
    }

    private func makeStore(fixture: String, missions: Bool = false) throws -> AgentMapStore {
        let home = UISnapshotMode.isolatedHome.appendingPathComponent(UUID().uuidString)
        let store = AgentMapStore(clearedURL: home.appendingPathComponent("tucked.json"), markDoneURL: home.appendingPathComponent("removed.json"))
        let snapshot = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_CC_FIXTURE": fixture]))
        store.apply(snapshot)
        var sessions: [LiveSession] = []
        func walk(_ node: AgentNode, parent: String? = nil) {
            sessions.append(LiveSession(id: node.id, parentId: parent, title: node.title,
                droneCategory: parent == nil ? "nova" : "sentinel", state: .tool, status: "Reviewing sample notes",
                startedAt: Date().addingTimeInterval(-300), lastActivityAt: Date(), isRunning: true, live: true))
            node.children.forEach { walk($0, parent: node.id) }
        }
        snapshot.sections.flatMap(\.roots).forEach { walk($0) }
        if fixture == "3" {
            sessions[0].title = "Garden planner"
            sessions[1].title = "Notebook export"
            sessions[2].title = "Palette study"
            let root = sessions[0].id
            sessions.append(LiveSession(id: "sample-child", parentId: root, title: "Review sample layout", droneCategory: "nebula",
                state: .thinking, status: "Checking spacing", startedAt: Date(), lastActivityAt: Date(), isRunning: true, live: true))
            sessions.append(LiveSession(id: "sample-grandchild", parentId: "sample-child", title: "Check sample contrast", droneCategory: "sentinel",
                state: .tool, status: "Checking contrast", startedAt: Date(), lastActivityAt: Date(), isRunning: true, live: true))
        }
        let live = LiveSessionsSnapshot(sessions: sessions)
        LiveSessionStore.shared.installUISnapshot(live)
        let now = Date()
        let asks: [MissionAsk] = missions ? [
            MissionAsk(id: "ask-colours", title: "Palette review: choose colours", createdAt: now, updatedAt: now,
                status: "Waiting", question: "Which sample palette should we use?", needsSince: now.addingTimeInterval(-420)),
            MissionAsk(id: "ask-export", title: "Notebook export: build archive", createdAt: now, updatedAt: now,
                status: "Working", ownerID: sessions[1].id, lastUpdate: "Building the sample archive"),
            MissionAsk(id: "ask-plan", title: "Garden planner: arrange cards", createdAt: now, updatedAt: now,
                status: "Prioritised", lastUpdate: "Ready for the next pass", priority: 1),
            MissionAsk(id: "ask-search", title: "Sample search: refine filters", createdAt: now, updatedAt: now,
                status: "Prioritised", lastUpdate: "Review filter labels", priority: 2),
            MissionAsk(id: "ask-notes", title: "Reading list: sort notes", createdAt: now, updatedAt: now,
                status: "Done", lastUpdate: "Sample notes sorted", doneAt: now.addingTimeInterval(-600))
        ] : []
        store.applyMissionSource(MissionBoard(missions: MissionEngine.group(asks), now: now), live: live, now: now)
        if missions {
            for column in [MissionColumn.waiting, .active, .prioritised, .done] {
                XCTAssertFalse(store.missions.cards(column).isEmpty, "Missing \(column) fixture")
            }
        }
        return store
    }

    private func seedSpeech(_ vm: DashboardViewModel) {
        let text = ["Reviewing the sample layout.", "The archive is ready.", "Checking card spacing.", "The labels are clearer.", "Comparing two palettes.", "The plan is ready."]
        let categories = ["pulsar", "nova", "nebula", "sentinel", "voyager", "echo"]
        vm.playback.recentLines = text.enumerated().map { i, line in
            PlaybackState.SpokenLine(id: "speech-\(i)", timestamp: Date().addingTimeInterval(Double(-i * 65)), category: categories[i], text: line)
        }
        vm.lipSync.start(voiceName: "Daniel", envelope: Array(repeating: 0.65, count: 12000))
        vm.playback.isPlaying = true
        vm.playback.currentId = "speech-0"
        vm.playback.currentAgentCategory = "pulsar"
        vm.playback.currentText = text[0]
        vm.playback.sessionName = "Garden planner"
        vm.playback.sessionRef = "fixture-0"
        vm.playback.currentType = "speak"
        vm.playback.queuedCount = 2
    }

    private func framedSize(content: CGSize) -> CGSize {
        OffscreenTestWindow.frameRect(forContentRect: CGRect(origin: .zero, size: content),
                                      styleMask: [.titled, .closable]).size
    }

    private func mount<V: View>(_ view: V, size: CGSize, titled: Bool = false) async throws -> OffscreenTestWindow {
        progress("mount \(Int(size.width))x\(Int(size.height))")
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size),
            styleMask: titled ? [.titled, .closable, .miniaturizable, .resizable] : [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: view
            .defaultAppStorage(defaults)
            .environment(\.colorScheme, dark ? .dark : .light)
            .transaction { $0.disablesAnimations = true }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DesignTokens.surface))
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        try await settle(window)
        // Sizes describe the whole main window, including its native unified toolbar.
        if titled { window.setFrame(CGRect(origin: OffscreenTestWindow.origin, size: size), display: true) }
        else { window.setContentSize(size) }
        try await settle(window)
        for web in descendants(host).compactMap({ $0 as? WKWebView }) where !web.isHiddenOrHasHiddenAncestor {
            XCTAssertFalse(web.configuration.websiteDataStore.isPersistent)
            guard checkedWebViews.insert(ObjectIdentifier(web)).inserted else { continue }
            let deadline = Date().addingTimeInterval(10)
            while (web.isLoading || web.title != "UI snapshot") && Date() < deadline { try await SafeSleep.sleep(.milliseconds(50)) }
            // Keep native surfaces reviewable when the host cannot start WebKit. Any visible
            // missing pane fails its capture and is listed in INDEX; never emit a blank substitute.
            if web.title == "UI snapshot" {
                XCTAssertTrue(web.url?.isFileURL == true)
                XCTAssertEqual(web.url?.deletingLastPathComponent().resolvingSymlinksInPath(), UISnapshotMode.isolatedHome.resolvingSymlinksInPath())
                let title = try await web.evaluateJavaScript("String(document.querySelector('h1') ? document.querySelector('h1').textContent : '')") as? String
                XCTAssertTrue(["claude.ai content", "Slack content"].contains(title ?? ""), "Only local neutral HTML may be loaded")
            }
        }
        XCTAssertEqual(window.frame.origin, OffscreenTestWindow.origin)
        XCTAssertEqual(window.alphaValue, 0)
        XCTAssertFalse(window.isOnAnyScreen)
        return window
    }

    private func settle(_ window: OffscreenTestWindow) async throws {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        // XCTest owns settling; no sleeps or screenshot-only layout work in a View.
        try await SafeSleep.sleep(.milliseconds(120))
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    private func captureVerticalSegments(_ window: OffscreenTestWindow, surface: String, size: CGSize, fixture: String) async throws {
        try await settle(window)
        let scroll = descendants(window.contentView!).compactMap { $0 as? NSScrollView }
            .filter { ($0.documentView?.bounds.height ?? 0) > $0.contentView.bounds.height + 2 }
            .max { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) }
        guard let scroll, let document = scroll.documentView else {
            try await capture(window, surface: surface + "-01", size: size, fixture: fixture)
            return
        }
        var offset: CGFloat = 0
        var segment = 1
        while true {
            let maxOffset = max(0, document.bounds.height - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: document.isFlipped ? offset : maxOffset - offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(window)
            try await capture(window, surface: surface + String(format: "-%02d", segment), size: size,
                fixture: fixture + "; scroll y=\(Int(offset)) of \(Int(maxOffset))")
            if offset >= maxOffset { break }
            offset = min(maxOffset, offset + scroll.contentView.bounds.height * 0.82)
            segment += 1
            XCTAssertLessThan(segment, 40, "Scroll content did not converge")
            if segment >= 40 { break }
        }
    }

    private func scrollHorizontalToEnd(_ window: OffscreenTestWindow) async throws {
        let scroll = try XCTUnwrap(descendants(window.contentView!).compactMap { $0 as? NSScrollView }
            .first { ($0.documentView?.bounds.width ?? 0) > $0.contentView.bounds.width + 100 })
        let end = max(0, (scroll.documentView?.bounds.width ?? 0) - scroll.contentView.bounds.width)
        scroll.contentView.scroll(to: CGPoint(x: end, y: scroll.contentView.bounds.minY))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(window)
    }

    private func capture(_ window: OffscreenTestWindow, surface: String, size: CGSize, fixture: String) async throws {
        progress("capture \(surface) \(appearance) \(Int(size.width))")
        let view = try XCTUnwrap(window.styleMask.contains(.titled) ? window.contentView?.superview : window.contentView)
        let cached = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: cached)
        let image = try XCTUnwrap(cached.cgImage)
        // Explicit 1px/point raster, independent of the machine's Retina backing scale.
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        // Await remote WebKit rendering before entering the thread-local AppKit graphics context.
        var pages: [(NSImage, CGRect)] = []
        for web in descendants(view).compactMap({ $0 as? WKWebView }) where !web.isHiddenOrHasHiddenAncestor && web.bounds.width > 2 {
            var ancestor: NSView? = web
            var visible = true
            while let current = ancestor, current !== view {
                if current.alphaValue == 0 || current.isHidden || current.layer?.opacity == 0 { visible = false; break }
                ancestor = current.superview
            }
            guard visible else { continue }
            let rect = web.convert(web.bounds, to: view)
            guard rect.intersection(view.bounds).width > 2 else { continue }
            guard web.title == "UI snapshot" else {
                let name = "\(surface)-\(appearance)-\(Int(size.width)).png"
                omitted.append(name)
                XCTFail("Local WebKit page unavailable for \(name); host must allow WebKit helper services. No substitute PNG written.")
                return
            }
            let webImage = try await web.takeSnapshot(configuration: nil)
            let sx = size.width / view.bounds.width, sy = size.height / view.bounds.height
            let y = view.isFlipped ? view.bounds.height - rect.maxY : rect.minY
            pages.append((webImage, CGRect(x: rect.minX * sx, y: y * sy, width: rect.width * sx, height: rect.height * sy)))
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.windowBackgroundColor.setFill()
        NSRect(origin: .zero, size: size).fill()
        NSImage(cgImage: image, size: size).draw(in: NSRect(origin: .zero, size: size))
        // WebKit is remotely composited; preserve its actual position inside the native chrome.
        for (page, rect) in pages { page.draw(in: rect) }
        NSGraphicsContext.restoreGraphicsState()
        try assertNonBlank(bitmap, label: surface)
        let data = try cappedPNG(bitmap, keepSize: Int(size.width) == 1280)
        let name = "\(surface)-\(appearance)-\(Int(size.width)).png"
        try data.write(to: destination.appendingPathComponent(name), options: .atomic)
        let decoded = try XCTUnwrap(NSBitmapImageRep(data: data))
        try assertNonBlank(decoded, label: name)
        if Int(size.width) == 1280 { XCTAssertEqual(decoded.pixelsWide, 1280); XCTAssertEqual(decoded.pixelsHigh, 800) }
        entries.append(Entry(name: name, surface: surface, window: size,
            pixels: CGSize(width: decoded.pixelsWide, height: decoded.pixelsHigh), appearance: appearance, fixture: fixture, bytes: data.count))
    }

    private func cappedPNG(_ bitmap: NSBitmapImageRep, keepSize: Bool) throws -> Data {
        var png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        // Bounded colour quantisation preserves text geometry and the required 1280 1:1 variant.
        // Try full colour first; only reduce RGB precision when the encoded PNG exceeds 300 KB.
        for bits in stride(from: 7, through: 3, by: -1) where png.count > 300_000 {
            let mask = UInt8(255 << (8 - bits) & 255)
            let bytes = try XCTUnwrap(bitmap.bitmapData)
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    let p = y * bitmap.bytesPerRow + x * 4
                    for channel in 0..<3 { bytes[p + channel] &= mask }
                }
            }
            png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        if png.count > 300_000 && !keepSize {
            let image = NSImage(cgImage: try XCTUnwrap(bitmap.cgImage), size: bitmap.size)
            for scale in [0.9, 0.8, 0.7, 0.6] {
                let size = CGSize(width: Int(CGFloat(bitmap.pixelsWide) * scale), height: Int(CGFloat(bitmap.pixelsHigh) * scale))
                let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                image.draw(in: CGRect(origin: .zero, size: size))
                NSGraphicsContext.restoreGraphicsState()
                png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                if png.count <= 300_000 { break }
            }
        }
        XCTAssertLessThanOrEqual(png.count, 300_000)
        guard png.count <= 300_000 else { throw SnapshotError.oversize }
        return png
    }

    static func pixelVariance(_ image: NSBitmapImageRep) -> Double {
        var sum = 0.0, squared = 0.0, count = 0.0
        for y in stride(from: 0, to: image.pixelsHigh, by: 8) {
            for x in stride(from: 0, to: image.pixelsWide, by: 8) {
                guard let colour = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let luminance = (colour.redComponent + colour.greenComponent + colour.blueComponent) / 3 * 255
                sum += luminance; squared += luminance * luminance; count += 1
            }
        }
        return squared / max(1, count) - pow(sum / max(1, count), 2)
    }

    private func assertNonBlank(_ image: NSBitmapImageRep, label: String) throws {
        guard Self.pixelVariance(image) > 20 else {
            XCTFail("Blank or near-blank snapshot: \(label)")
            throw SnapshotError.blank
        }
    }

    /// Only remove filenames owned by our previous manifest; leave unrelated output untouched.
    private func clearPreviousRun() throws {
        let index = destination.appendingPathComponent("INDEX.md")
        guard let previous = try? String(contentsOf: index, encoding: .utf8),
              previous.hasPrefix("# Pulsar UI snapshots") else { return }
        let pattern = try NSRegularExpression(pattern: #"\| \[([a-z0-9()-]+\.png)\]"#)
        let text = previous as NSString
        for match in pattern.matches(in: previous, range: NSRange(location: 0, length: text.length)) {
            let url = destination.appendingPathComponent(text.substring(with: match.range(at: 1)))
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }

    private func writeIndex() throws {
        var text = """
        # Pulsar UI snapshots

        Generated by `UISnapshotHarness.testAllSurfaces` from the shipping app types.
        `scripts/ui-snapshots.sh` builds and runs these captures in release configuration.
        All windows are transparent `OffscreenTestWindow`s at (-40000, -40000).
        Fixtures only: ephemeral local WebKit pages, isolated preferences/storage, fake CLI probe,
        invented asks/sessions and six timed transcript lines. No daemon connection, real sessions,
        speech history, account photo, cookies, chat or Slack content is read.
        Main-window sizes include the native unified toolbar. PNGs are at most 300,000 bytes;
        1280×800 captures stay exactly 1 pixel per point. RGB precision may be reduced to meet the cap.
        Settings and menu content scroll with 18% overlap, including the bottom segment.
        This branch has eight onboarding steps (0–7), including Connect to Claude; it has no
        separate Connect Claude Code step. Both connection states are captured with a fake CLI runner.
        Inventory: main window, mission inspector, settings sheet (installation options expanded),
        onboarding, menu-bar Team and Settings, About, both web panes, native sign-in popup chrome,
        and Settings web-panel sheets. All web content is the neutral local HTML; no external
        authentication or system permission dialog is opened.

        | PNG | Surface | Window (pt) | PNG (px) | Appearance | Fixture | Bytes |
        | --- | --- | --- | --- | --- | --- | ---: |
        """
        if !completedMatrix || !omitted.isEmpty {
            text = text.replacingOccurrences(of: "# Pulsar UI snapshots\n", with:
                "# Pulsar UI snapshots\n\n**Incomplete run: \(entries.count) PNGs; \(omitted.count) unavailable web captures. XCTest did not pass.**\n")
        }
        for e in entries.sorted(by: { $0.name < $1.name }) {
            text += "\n| [\(e.name)](\(e.name)) | \(e.surface) | \(Int(e.window.width))×\(Int(e.window.height)) | \(Int(e.pixels.width))×\(Int(e.pixels.height)) | \(e.appearance) | \(e.fixture) | \(e.bytes) |"
        }
        text += "\n"
        if !omitted.isEmpty {
            text += "\n## Incomplete run: WebKit unavailable\n\nThe host prevented local WebKit pages from loading. The XCTest failed. These captures were omitted; no blank or mock replacements were written:\n\n"
            text += omitted.sorted().map { "- `\($0)`" }.joined(separator: "\n") + "\n"
        }
        try text.write(to: destination.appendingPathComponent("INDEX.md"), atomically: true, encoding: .utf8)
    }

    private func progress(_ message: String) { FileHandle.standardError.write(Data("UI_SNAPSHOT_PROGRESS \(message)\n".utf8)) }

    private func dispose(_ window: OffscreenTestWindow) { window.orderOut(nil); window.contentView = nil; window.close() }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func slug(_ value: String) -> String { value.lowercased().replacingOccurrences(of: " ", with: "-").replacingOccurrences(of: ".", with: "-") }
    private enum SnapshotError: Error { case oversize, blank }
}

@MainActor
final class UISnapshotHarnessValidationTests: XCTestCase {
    func testPixelVarianceRejectsSolidRasterAndAcceptsContent() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 128,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try XCTUnwrap(bitmap.bitmapData)
        bytes.initialize(repeating: 255, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        XCTAssertEqual(UISnapshotHarness.pixelVariance(bitmap), 0, accuracy: 0.001)
        for y in 32..<96 {
            for x in 32..<96 {
                let offset = y * bitmap.bytesPerRow + x * 4
                bytes[offset] = 0; bytes[offset + 1] = 0; bytes[offset + 2] = 0
            }
        }
        XCTAssertGreaterThan(UISnapshotHarness.pixelVariance(bitmap), 20)
    }
}
