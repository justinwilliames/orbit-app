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
    private var mountedWindows: [OffscreenTestWindow] = []
    private var omitted: [String] = []
    private var rejected: [String: String] = [:]
    private var completedMatrix = false
    private var checkedWebViews = Set<ObjectIdentifier>()
    // Only this exact, explicitly injected view may bypass the offline capture policy.
    private var liveWebView: WKWebView?
    private var livePageImage: NSImage?
    private var destination = URL(fileURLWithPath: "/tmp")
    private var dark = false
    private let sizes = [CGSize(width: 1440, height: 900), CGSize(width: 1280, height: 800)]
    private var defaults: UserDefaults { UISnapshotMode.defaults }
    private var reviewTheme: ColourTheme?
    private var appearance: String { (reviewTheme.map { $0.rawValue + "-" } ?? "") + (dark ? "dark" : "light") }

    /// Existing artifact only: no CLI, publish tool, UI interaction, or unrelated page load.
    func testLiveArtifactSurfaces() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PULSAR_ARTIFACT_LIVE_TEST"] == "1",
              let value = env["PULSAR_ARTIFACT_LIVE_URL"], !value.isEmpty else {
            throw XCTSkip("Set both PULSAR_ARTIFACT_LIVE_TEST=1 and PULSAR_ARTIFACT_LIVE_URL for read-only live captures.")
        }
        let url = try XCTUnwrap(URL(string: value))
        XCTAssertNotNil(ChatArtifactURL.identity(url))
        guard ChatArtifactURL.identity(url) != nil else { return }
        let path = try XCTUnwrap(env["PULSAR_UI_SNAPSHOTS"])
        guard !path.isEmpty else { throw XCTSkip("Set PULSAR_UI_SNAPSHOTS to the live output directory.") }
        destination = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: UISnapshotMode.isolatedHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: UISnapshotMode.isolatedHome) }
        // WebKit namespaces named stores by the host's bundle identifier as well
        // as UUID. A normal xctest host would silently open a different store.
        let infoURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        let appInfo = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), format: nil) as? [String: Any])
        let appID = try XCTUnwrap(appInfo["CFBundleIdentifier"] as? String)
        guard Bundle.main.bundleIdentifier == appID else {
            XCTFail("Use scripts/ui-snapshots.sh: live WebKit requires Pulsar's bundle identity to select the existing store.")
            return
        }
        _ = NSApplication.shared
        let store = ChiefOfStaffWebModel.persistentWebsiteDataStore()
        XCTAssertTrue(store.isPersistent)
        let pool = WKProcessPool()
        let size = CGSize(width: 1280, height: 800)
        var results = ["# Read-only live artifact capture", "URL: \(url.absoluteString)",
            "Uses Pulsar's persistent claude.ai website data store. No publishing or page interaction."]
        defer {
            let rows = entries.map { "- [\($0.name)](\($0.name)) — \($0.fixture)" }
            try? (results + rows).joined(separator: "\n\n").write(
                to: destination.appendingPathComponent("LIVE-ARTIFACT-RESULTS.md"), atomically: true, encoding: .utf8)
        }
        for isDark in [false, true] {
            dark = isDark
            let model = NativeChatModel(accounts: ClaudeAccounts(home: UISnapshotMode.isolatedHome),
                permissions: PermissionCenter(home: UISnapshotMode.isolatedHome), resolve: { nil })
            // Exercise URL discovery from exactly one assistant turn, with no transport.
            let turn: [String: Any] = ["type": "assistant", "message": ["content": [["type": "text", "text": url.absoluteString]]]]
            var stream = try JSONSerialization.data(withJSONObject: turn)
            stream.append(0x0a)
            model.receive(stream)
            XCTAssertEqual(model.entries.filter { $0.kind == .assistant }.count, 1)
            XCTAssertEqual(model.entries.filter { $0.kind == .artifact }.count, 1)
            let card = try XCTUnwrap(model.entries.first { $0.kind == .artifact })
            XCTAssertEqual(card.url, url)
            let loader = LiveArtifactPage()
            let config = ChatArtifactPane.configuration(store: store, pool: pool)
            config.preferences.inactiveSchedulingPolicy = .none
            let web = WKWebView(frame: .zero, configuration: config)
            web.navigationDelegate = loader
            web.uiDelegate = loader
            web.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            liveWebView = web
            livePageImage = nil
            let noLoads = ChatArtifactPreviews(permitsLoading: false)
            model.openLink(url, title: card.text)
            let expanded = try await mount(NativeChatView(model: model, previews: noLoads, makeLinkWebView: { web }), size: size)
            // Mount before loading so both readiness and rendering concern the visible pane.
            web.load(URLRequest(url: url))
            let deadline = Date().addingTimeInterval(20)
            while Date() < deadline && !loader.complete && loader.failure == nil {
                loader.sample(web)
                try await SafeSleep.sleep(.milliseconds(50))
            }
            let status = loader.status(web)
            if !loader.complete { web.stopLoading() }
            try await settle(expanded)
            progress("live \(appearance): \(status)")
            // Snapshot is separately bounded: blocked WebKit helpers must not hang XCTest.
            var snapshotDone = false
            web.takeSnapshot(with: nil) { image, error in
                guard self.liveWebView === web else { return }
                self.livePageImage = image
                loader.snapshotFailure = error?.localizedDescription
                snapshotDone = true
            }
            let snapshotDeadline = Date().addingTimeInterval(5)
            while !snapshotDone && Date() < snapshotDeadline { try await SafeSleep.sleep(.milliseconds(50)) }
            let pageImage = livePageImage
            let diagnostic = status + (pageImage == nil ? "; WebKit pixels unavailable: " + (loader.snapshotFailure ?? "snapshot timed out") : "")
            try await capture(expanded, surface: "chat-artifact-expanded-live", size: size, fixture: diagnostic)
            dispose(expanded)
            liveWebView = nil
            livePageImage = nil
            model.closeLink()
            // Reuse this very page's pixels/title for the card; no second network load.
            let pageTitle = loader.complete && web.url.flatMap(ChatArtifactURL.identity) == ChatArtifactURL.identity(url) ? web.title : nil
            model.artifactPageLoaded(url, title: pageTitle)
            let previews = ChatArtifactPreviews(permitsLoading: false,
                initialPreviews: [url: .init(image: pageImage, title: pageTitle)])
            let window = try await mount(NativeChatView(model: model, previews: previews), size: size)
            let title = try XCTUnwrap(model.entries.first { $0.kind == .artifact }).text
            XCTAssertTrue(Self.visibleText(in: window).contains(title.lowercased().replacingOccurrences(of: "’", with: "'")))
            try await capture(window, surface: "chat-artifact-card-live", size: size,
                fixture: "Card title: \(title); " + diagnostic)
            dispose(window)
            results.append("\(appearance): card title **\(title)**; expanded view: \(diagnostic)")
            web.stopLoading()
            web.navigationDelegate = nil
            web.uiDelegate = nil
            // Capture even a sign-in/error page, but do not call a blocked renderer a pass.
            XCTAssertTrue(loader.complete, "Live page did not finish navigation + document.readyState complete: " + diagnostic)
            XCTAssertNotNil(pageImage, "Live WebKit pixels unavailable: " + diagnostic)
        }
    }

    @MainActor
    private final class LiveArtifactPage: NSObject, WKNavigationDelegate, WKUIDelegate {
        var finished = false
        var complete = false
        var failure: String?
        var snapshotFailure: String?
        private var sampling = false
        private var pageKind = "not loaded"

        // Read the existing app key only; never create a key or open a keychain prompt.
        @objc(_webCryptoMasterKeyForWebView:)
        func webCryptoMasterKey(forWebView webView: WKWebView) -> Data? {
            guard let data = try? Data(contentsOf: WebCryptoMasterKey.url), data.count == 16 else { return nil }
            return data
        }
        @objc(_webCryptoMasterKeyForWebView:completionHandler:)
        func webCryptoMasterKey(forWebView webView: WKWebView, completionHandler: @escaping (Data?) -> Void) {
            completionHandler(webCryptoMasterKey(forWebView: webView))
        }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            finished = false; complete = false
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failure = error.localizedDescription }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failure = error.localizedDescription }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failure = "WebKit content process terminated" }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // Only passive HTTPS document loads; redirects to claude.ai login remain visible.
            let url = action.request.url
            let main = action.targetFrame?.isMainFrame != false
            let allowed = action.navigationType != .linkActivated && action.navigationType != .formSubmitted
                && action.request.httpMethod == "GET" && url?.scheme == "https"
                && (!main || url?.host?.lowercased() == "claude.ai")
            decisionHandler(allowed ? .allow : .cancel)
        }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) { completionHandler() }
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) { completionHandler(false) }
        func sample(_ web: WKWebView) {
            guard finished, !web.isLoading, !sampling else { return }
            sampling = true
            web.evaluateJavaScript("""
                (() => {
                    const body = (document.body?.innerText || '').toLowerCase();
                    const path = location.pathname.toLowerCase();
                    const signIn = /\\b(log in|sign in|continue with google|continue with email)\\b/.test(body)
                        || /\\/(login|signin|sign-in)(\\/|$)/.test(path);
                    const error = /something went wrong|unable to load|artifact not found|page not found|access denied|403 forbidden|404 not found/.test(body);
                    return {ready: document.readyState, kind: signIn ? 'sign-in page' : error ? 'error page' : 'artifact page candidate (inspect PNG)'};
                })()
                """) { value, error in
                    self.sampling = false
                    if let value = value as? [String: String], value["ready"] == "complete", self.finished, !web.isLoading {
                        self.complete = true
                        self.pageKind = value["kind"] ?? "unknown page"
                    } else if let error { self.failure = "Readiness check failed: " + error.localizedDescription }
                }
        }
        func status(_ web: WKWebView) -> String {
            if let failure { return "load error: " + failure }
            guard complete else { return "timed out after 20 s; navigation finished=\(finished); document.readyState complete=false" }
            return pageKind + "; navigation finished=true; document.readyState complete=true; page title: " + (web.title ?? "(none)")
        }
    }

    /// Lane 3e's focused, offline matrix uses the shipping chat/card/expanded overlay.
    private func captureArtifactSurfaces() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/artifact-stream.jsonl")
        let size = CGSize(width: 1280, height: 800)
        for isDark in [false, true] {
            dark = isDark
            let model = NativeChatModel(accounts: ClaudeAccounts(home: UISnapshotMode.isolatedHome),
                permissions: PermissionCenter(home: UISnapshotMode.isolatedHome), resolve: { nil })
            model.receive(try Data(contentsOf: fixture))
            let card = try XCTUnwrap(model.entries.first { $0.kind == .artifact })
            let previews = ChatArtifactPreviews()
            let window = try await mount(NativeChatView(model: model, previews: previews), size: size)
            let deadline = Date().addingTimeInterval(15)
            while previews.previews[card.url!] == nil && Date() < deadline { try await SafeSleep.sleep(.milliseconds(50)) }
            try await settle(window)
            try await capture(window, surface: "chat-artifact-card", size: size,
                fixture: previews.previews[card.url!]?.image == nil ? "Artifact stream fixture; icon fallback; WebKit unavailable; no network" : "Artifact stream fixture; native offline placeholder thumbnail; no account or network")
            dispose(window)
            model.openLink(try XCTUnwrap(card.url), title: card.text)
            let expanded = try await mount(NativeChatView(model: model, previews: previews), size: size)
            try await capture(expanded, surface: "chat-artifact-expanded", size: size,
                fixture: "same fixture URL; expanded in-app sheet; disclosed native offline placeholder")
            dispose(expanded)
            model.closeLink()
        }
    }

    /// Lane B8: fixed, generic readings; never inspect the host or launch a process.
    private func captureSystemHealthSurfaces() async throws {
        var math = HealthMath(), snapshot = HealthSnapshot()
        for second in stride(from: 0, through: 598, by: 2) {
            let processes = [
                ProcessReading(pid: 100, parent: 1, name: "Pulsar", identity: "fixture", cpuNanoseconds: UInt64(second) * 8_000_000, footprint: UInt64(220_000_000 + second * 40_000)),
                ProcessReading(pid: 200, parent: 1, name: "claude", identity: "fixture", cpuNanoseconds: UInt64(second) * 1_000_000_000, footprint: 680_000_000),
                ProcessReading(pid: 201, parent: 200, name: "swift-frontend", identity: "fixture", cpuNanoseconds: UInt64(second) * 220_000_000, footprint: 340_000_000)]
            let raw = HealthRawReading(time: Double(second), processes: processes, hostTicks: [UInt64(second * 20), UInt64(second * 8), UInt64(second * 72), 0],
                memoryUsed: 9_400_000_000, pressure: 1, swapUsed: 128_000_000, gpu: 18 + sin(Double(second) / 30) * 9,
                thermal: "Nominal", diskFree: 240_000_000_000, battery: 84, power: "AC Power")
            snapshot = math.ingest(raw, pulsarPID: 100, owners: [200: "sample-session"])
        }
        snapshot.usage = ["Claude · Default · Connected · Plan: Sample plan · Limit: unknown", "Codex · Connected · Limit: 72% remaining"]
        let model = SystemHealthModel(sampler: SystemHealthSampler())
        model.snapshot = snapshot
        for isDark in [false, true] {
            dark = isDark
            for width in [1280, 360] {
                let size = CGSize(width: width, height: width == 360 ? 1600 : 960)
                let window = try await mount(SystemHealthView(model: model, fixture: true), size: size)
                try await capture(window, surface: width == 360 ? "system-health-narrow" : "system-health", size: size,
                    fixture: "Fixed generic host/process counters; 300 samples; no host data or actions")
                XCTAssertFalse(window.isOnAnyScreen)
                dispose(window)
            }
        }
    }

    func testLiveListContinuationProof() async throws {
        guard let path = ProcessInfo.processInfo.environment["PULSAR_UI_SNAPSHOTS"], !path.isEmpty else {
            throw XCTSkip("Set PULSAR_UI_SNAPSHOTS for live-list continuation proofs")
        }
        destination = URL(fileURLWithPath: path).appendingPathComponent("visual")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: UISnapshotMode.isolatedHome, withIntermediateDirectories: true)
        let previousTheme = ThemeStore.shared.selected
        defer {
            for window in mountedWindows.reversed() { dispose(window) }
            ModuleLayoutStore.shared.apply(.default)
            ThemeStore.shared.selected = previousTheme
            LiveSessionStore.shared.installUISnapshot(LiveSessionsSnapshot())
            defaults.removePersistentDomain(forName: "Pulsar.UISnapshots.\(ProcessInfo.processInfo.processIdentifier)")
            try? FileManager.default.removeItem(at: UISnapshotMode.isolatedHome)
        }
        _ = NSApplication.shared
        ThemeStore.shared.selected = .dusk
        defaults.set(true, forKey: "onboarding.complete")
        defaults.set(true, forKey: "orchestrator.sidebarHintDismissed")
        defaults.set(false, forKey: NativeChatSettings.fallbackKey)
        SetupStatus.snapshotValue = try await FakeCLIRunner(connected: true).readStatus()
        ClaudeConnection.shared.accept(UISnapshotMode.connectionStatus())
        let vm = DashboardViewModel(), slack = SlackWebModel(), setup = SetupModel()
        for (surface, fixture, isDark, size) in [
            ("command-centre-8x3", "8x3", false, CGSize(width: 1280, height: 800)),
            ("modules-default", "3", false, CGSize(width: 1280, height: 800))
        ] {
            dark = isDark
            ModuleLayoutStore.shared.apply(.default)
            let store = try makeStore(fixture: fixture, missions: fixture == "3")
            let window = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm), size: size, titled: true)
            let workspace = try XCTUnwrap(descendants(window.contentView!).compactMap { $0 as? ModuleWorkspaceView }.first)
            let map = try XCTUnwrap(workspace.modules[.map])
            let scroll = try XCTUnwrap(descendants(map.content).compactMap { $0 as? NSScrollView }.first)
            let overflow = try XCTUnwrap(scroll.documentView).bounds.height > scroll.contentView.bounds.height
            let mapText = Self.visibleText(in: window, roots: [map])
            XCTAssertEqual(mapText.contains("scroll for more"), overflow, mapText)
            XCTAssertEqual(mapText.contains("scroll live work"), overflow, mapText)
            print("LIVE_LIST_PROOF surface=\(surface) overflow=\(overflow) viewport=\(scroll.contentView.bounds.height) content=\(scroll.documentView!.bounds.height)")
            try await capture(window, surface: surface, size: size, fixture: "Native live-list continuation; public \(fixture) fixture; shipping Default layout")
            dispose(window)
        }
    }

    func testAllSurfaces() async throws {
        defer { for window in mountedWindows.reversed() { dispose(window) } }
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
        PulsarAppInfo.snapshotMetadata["NSHumanReadableCopyright"] = "© 2026 Orbit contributors. Forked from speak (MIT)."
        _ = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previousAX = NSApplication.shared.accessibilityAttributeValue(enhanced)
        NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApplication.shared.accessibilitySetValue(previousAX, forAttribute: enhanced) }
        NSAnimationContext.current.duration = 0
        defaults.set(false, forKey: NativeChatSettings.fallbackKey)
        defaults.set(true, forKey: "onboarding.voiceStepAdded")
        defaults.set(true, forKey: "agentBar.expanded")
        defaults.set(300.0, forKey: "agentBar.width")
        defaults.set(true, forKey: "onboarding.complete")
        defaults.set(true, forKey: "orchestrator.sidebarHintDismissed")
        defaults.set(0.5, forKey: "commandCentre.slackRatio")
        SetupStatus.snapshotValue = try await FakeCLIRunner(connected: true).readStatus()
        let updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil).updater
        let vm = DashboardViewModel()
        vm.connectionStatus = .connected
        ClaudeConnection.shared.accept(ClaudeCLIStatus(path: URL(fileURLWithPath: "/fixture/bin/claude"), loggedIn: true, verifiedAt: Date()))
        vm.settings = try JSONDecoder().decode(DaemonSettings.self, from: Data("{\"voices\":\"all\",\"muted\":false,\"expletives_enabled\":false}".utf8))
        let slack = SlackWebModel()
        let setup = SetupModel()

        for isDark in [false, true] {
            dark = isDark
            ClaudeConnection.shared.accept(UISnapshotMode.connectionStatus())
            for size in sizes {
                seedSpeech(vm)
                for tab in CommandCentreView.Tab.allCases {
                    let store = try makeStore(fixture: "3", missions: true)
                    ModuleLayoutStore.shared.hide(.slack)
                    let window = try await mount(CommandCentreView(store: store, slack: slack, setup: setup,
                        viewModel: vm, initialTab: tab), size: size, titled: true)
                    try await capture(window, surface: slug(tab.rawValue), size: size,
                        fixture: tab == .chief ? "live-nested + six timed lines + speaking; local Claude/Slack HTML" : "CC=3 + mixed asks (waiting/active/prioritised/done)")
                    dispose(window)
                }
                for fixture in ["1", "8x3"] {
                    let store = try makeStore(fixture: fixture)
                    ModuleLayoutStore.shared.hide(.slack)
                    let window = try await mount(CommandCentreView(store: store, slack: slack, setup: setup,
                        viewModel: vm, initialTab: .commandCentre), size: size, titled: true)
                    try await capture(window, surface: "command-centre-\(fixture)", size: size, fixture: "PULSAR_CC_FIXTURE=\(fixture) via CommandCentreFixture")
                    dispose(window)
                }
                let store = try makeStore(fixture: "3", missions: true)
                let ask = try XCTUnwrap(AnswerInbox.shared.snapshot.needsYou.first)
                let inspector = try await mount(FullAnswerPanel(inbox: .shared, ask: ask), size: size, titled: true)
                try await capture(inspector, surface: "mission-detail", size: size, fixture: "mixed asks; waiting mission inspector")
                dispose(inspector)
                try await captureInboxStates(store: store, slack: slack, setup: setup, vm: vm, size: size)

                for tab in [CommandCentreView.Tab.chief, .programs, .commandCentre] {
                    let empty = try makeStore(fixture: "0")
                    vm.playback.recentLines = []
                    vm.playback.isPlaying = false
                    ModuleLayoutStore.shared.hide(.slack)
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
            for personas in [true, false] {
                AgentPresentation.shared.personasEnabled = personas
                let mode = personas ? "personas" : "roles"
                vm.playback.stage.playbackStarted(category: "nova", id: "proof-nova", at: Date())
                vm.playback.audibleCategory = "nova"
                let stage = try await mount(CastStageView(viewModel: vm), size: CGSize(width: 300, height: 474))
                try await capture(stage, surface: "cast-stage-" + mode, size: CGSize(width: 300, height: 474), fixture: "entire cast; Software Engineer on stage; no audio")
                if !personas {
                    let labels = accessibilityLabels(stage.contentView!).joined(separator: "\n")
                    for drone in DroneRegistry.drones { XCTAssertTrue(labels.contains(drone.role), drone.role) }
                }
                dispose(stage)
                for (surface, content, size) in [
                    ("transcript", AnyView(CastTranscriptModule(viewModel: vm)), CGSize(width: 360, height: 720)),
                    ("popover-roster", AnyView(RosterView()), CGSize(width: 480, height: 900)),
                    ("settings-general", AnyView(SettingsView(viewModel: vm, updater: updater, store: store)), CGSize(width: 700, height: 650)),
                    ("missions", AnyView(WorkLogView()), CGSize(width: 700, height: 700)),
                    ("map", AnyView(RoutingFlowView(store: store)), CGSize(width: 900, height: 700))
                ] {
                    let proof = try await mount(content, size: size)
                    try await capture(proof, surface: surface + "-" + mode, size: size, fixture: "persona preference " + mode + "; fixture sessions only")
                    if !personas && ["transcript", "popover-roster"].contains(surface) {
                        let labels = accessibilityLabels(proof.contentView!).joined(separator: "\n")
                        for drone in DroneRegistry.drones { XCTAssertTrue(labels.contains(drone.role), surface + ": " + drone.role) }
                    }
                    dispose(proof)
                }
            }
            AgentPresentation.shared.personasEnabled = true
            let reference = try await mount(NativeSidebarSpecimen(), size: CGSize(width: 300, height: 650))
            try await capture(reference, surface: "native-source-list-reference", size: CGSize(width: 300, height: 650), fixture: "system sidebar specimen; actual Finder capture unavailable")
            dispose(reference)

            let settings = try await mount(CommandCentreSettingsSheet(setup: setup, store: store, slack: slack,
                done: {}, openPulsarTeam: {}, openSlack: {}, installationOptionsExpanded: true),
                size: CGSize(width: 560, height: 680))
            try await captureVerticalSegments(settings, surface: "settings", size: CGSize(width: 560, height: 680),
                fixture: "generic setup; all installation options expanded; no user photo")
            dispose(settings)

            for step in OnboardingStep.allCases {
                defaults.set(step.rawValue, forKey: "onboarding.currentStep")
                defaults.set(false, forKey: "onboarding.welcomed")
                ClaudeConnection.shared.accept(ClaudeCLIStatus(loggedIn: false, verifiedAt: Date()))
                SetupStatus.snapshotValue = try await FakeCLIRunner(connected: false).readStatus()
                ClaudeConnection.shared.accept(UISnapshotMode.connectionStatus(connected: false))
                defaults.set(false, forKey: "onboarding.complete")
                defaults.set(false, forKey: "onboarding.skipped")
                let view = OnboardingView(setup: setup, slack: slack, store: store, openPulsarTeam: {}, openSlack: {})
                    .frame(width: 560).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                let size = CGSize(width: 1280, height: 800)
                let window = try await mount(view, size: size, titled: true)
                try await capture(window, surface: "onboarding-\(step.rawValue + 1)-\(slug(step.title))", size: size,
                    fixture: "step \(step.rawValue + 1): \(step.title); fake CLI unavailable; all permissions unset")
                dispose(window)
                if step == .claude {
                    ClaudeConnection.shared.accept(ClaudeCLIStatus(path: URL(fileURLWithPath: "/fixture/bin/claude"), loggedIn: true, verifiedAt: Date()))
                    SetupStatus.snapshotValue = try await FakeCLIRunner(connected: true).readStatus()
                    ClaudeConnection.shared.accept(UISnapshotMode.connectionStatus())
                    let connected = try await mount(view, size: size, titled: true)
                    try await capture(connected, surface: "onboarding-2-connect-claude-code-connected", size: size,
                        fixture: "Connect to Claude; fake CLI available, desktop found")
                    dispose(connected)
                }
            }
            vm.playback.isPlaying = false
            for unavailable in [false, true] {
                ClaudeConnection.shared.accept(UISnapshotMode.connectionStatus(connected: !unavailable))
                AnswerInbox.shared.installUISnapshot(InboxSnapshot(asks: unavailable ? [] : fixtureAsks()))
                let size = CGSize(width: 360, height: 44)
                let label = try await mount(MenuBarLabel(viewModel: vm, store: store), size: size)
                try await capture(label, surface: unavailable ? "menubar-badge-unavailable" : "menubar-badge-count", size: size,
                    fixture: unavailable ? "disconnected with no cache" : "eight open requests, which the menu bar count leaves out; actual MenuBarExtra label")
                dispose(label)
            }
            AnswerInbox.shared.installUISnapshot(InboxSnapshot(asks: fixtureAsks()))
            var ready = SetupStatus()
            ready.claudeCLIFound = true; ready.claudeLoggedIn = true; ready.seatsReady = true
            ready.hooksAndSkillsReady = true; ready.plugin = .installed; ready.voiceReady = true
            ready.teamSignedIn = true; ready.slackSignedIn = true
            SetupStatus.snapshotValue = ready
            ClaudeConnection.shared.accept(ClaudeCLIStatus(path: URL(fileURLWithPath: "/fixture/bin/claude"), loggedIn: true, verifiedAt: Date()))
            defaults.set(OnboardingStep.slack.rawValue, forKey: "onboarding.currentStep")
            defaults.set(true, forKey: "onboarding.welcomed")
            defaults.set(false, forKey: "onboarding.complete")
            var finished = false
            let readyView = OnboardingView(setup: setup, slack: slack, store: store, openPulsarTeam: {}, openSlack: {}, finish: { finished = true })
                .frame(width: 560).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            let readyWindow = try await mount(readyView, size: CGSize(width: 1280, height: 800), titled: true)
            try await capture(readyWindow, surface: "onboarding-9-ready-open-live-work", size: CGSize(width: 1280, height: 800), fixture: "all required checks ready; explicit finish action")
            XCTAssertTrue(Self.pressAccessibilityButton("Open live work", in: try XCTUnwrap(readyWindow.contentView)))
            try await settle(readyWindow)
            XCTAssertTrue(finished)
            XCTAssertTrue(defaults.bool(forKey: "onboarding.complete"))
            dispose(readyWindow)
            ModuleLayoutStore.shared.apply(.default)
            let firstWork = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm),
                size: CGSize(width: 1280, height: 800), titled: true)
            try await capture(firstWork, surface: "onboarding-opened-live-work", size: CGSize(width: 1280, height: 800),
                fixture: "Open live work pressed; finish callback and persisted completion verified; live workspace opens")
            dispose(firstWork)
            defaults.set(true, forKey: "onboarding.complete")
            ClaudeConnection.shared.accept(UISnapshotMode.connectionStatus())
            SetupStatus.snapshotValue = try await FakeCLIRunner(connected: true).readStatus()
            for tab in DashboardTab.allCases {
                let size = CGSize(width: 360, height: 600)
                let window = try await mount(PopoverRootView(viewModel: vm, updater: updater, initialTab: tab), size: size)
                try await captureVerticalSegments(window, surface: "menubar-\(slug(tab.rawValue))", size: size,
                    fixture: tab == .roster ? "bundled cast roster" : "generic settings; no history/photo/integrations")
                dispose(window)
            }
            for ask in fixtureAsks() {
                let size = CGSize(width: 360, height: 600)
                let window = try await mount(PopoverRootView(viewModel: vm, updater: updater, initialAskID: ask.id,
                    previewInitiallyExpanded: ask.kind == .approve_outward), size: size)
                try await captureVerticalSegments(window, surface: "menubar-review-" + ask.id, size: size,
                    fixture: "expanded full question and controls; " + ask.id)
                dispose(window)
            }
            for state in ["sent", "delivered", "refused-stale"] {
                var asks = fixtureAsks()
                let first = asks[0]
                let answer = InboxAnswer(id: "sample-answer", ask_id: first.id, ask_version: first.version,
                    kind: .answer, answer: "Ocean", idempotency_key: "sample", created_at: first.updatedAt)
                var snapshot = InboxSnapshot(asks: asks, answers: [answer])
                if state != "sent" {
                    snapshot.acks[answer.id] = InboxAck(id: answer.id, status: state == "delivered" ? .delivered : .stale, at: first.updatedAt)
                }
                if state == "refused-stale" {
                    asks[0].version += 1; asks[0].question = "Which sample palette should the revised cards use?"
                    snapshot.asks = asks
                }
                AnswerInbox.shared.installUISnapshot(snapshot)
                let size = CGSize(width: 360, height: 600)
                let window = try await mount(PopoverRootView(viewModel: vm, updater: updater, initialAskID: first.id), size: size)
                try await captureVerticalSegments(window, surface: "menubar-answer-" + state, size: size,
                    fixture: "answer outcome: " + state + "; current question review")
                dispose(window)
            }
            AnswerInbox.shared.installUISnapshot(InboxSnapshot(asks: fixtureAsks()))
            let aboutSize = framedSize(content: CGSize(width: 360, height: 420))
            let about = try await mount(AboutView(), size: aboutSize, titled: true)
            about.title = "About " + AppName.name
            try await capture(about, surface: "about", size: aboutSize, fixture: "shipping AboutView; app version/credits; generic copyright")
            dispose(about)
            for label in ["claude", "slack"] {
                let size = CGSize(width: 800, height: 800)
                let view = label == "claude" ? AnyView(ChiefOfStaffPanel(model: .shared)) : AnyView(SlackPanel(model: slack))
                let window = try await mount(view, size: size)
                try await capture(window, surface: "web-\(label)", size: size, fixture: "disclosed native offline placeholder: \(label == "claude" ? "claude.ai content" : "Slack content")")
                dispose(window)
                let popupSize = framedSize(content: CGSize(width: 480, height: 640))
                let web = label == "claude" ? try XCTUnwrap(ChiefOfStaffWebModel.shared.webView) : slack.webView
                let popup = try await mount(WebSignInSheet(webView: web, close: {}), size: popupSize, titled: true)
                try await capture(popup, surface: "web-\(label)-sign-in-sheet", size: popupSize,
                    fixture: "shipping native Close header; native offline placeholder; no WebKit page loaded")
                dispose(popup)
                let setupSize = CGSize(width: DesignTokens.Layout.setupWidth, height: DesignTokens.Layout.minimumWindow)
                let setupPanel = try await mount(SetupWebPanelSheet(selected: label == "claude" ? .team : .slack,
                    slack: slack, back: {}), size: setupSize)
                try await capture(setupPanel, surface: "settings-web-\(label)", size: setupSize,
                    fixture: "shipping Back to setup sheet; native offline placeholder; no WebKit page loaded")
                dispose(setupPanel)
            }
        }
        try await captureArtifactSurfaces()
        try await captureNativeModuleWorkspace()
        try await captureSystemHealthSurfaces()
        try await captureWaveBStates()
        completedMatrix = (testRun?.failureCount ?? 0) == 0
        XCTAssertEqual(Set(entries.map(\.name)).count, entries.count, "Every capture must have a unique filename")
        XCTAssertGreaterThan(entries.count + omitted.count, 70, "Guard against accidentally dropping the surface matrix")
        try writeIndex()
        print("UI_SNAPSHOTS: \(entries.count) PNGs at \(destination.path)")
        for entry in entries { print("UI_SNAPSHOT \(entry.name) \(entry.bytes) bytes") }
    }

    /// Native assembled-module capture remains available when the host cannot start
    /// WebKit helpers. Web modules are explicitly hidden; no replacement HTML is drawn.
    func testNeedsHotfixOwnerLayouts() async throws {
        guard let path = ProcessInfo.processInfo.environment["PULSAR_UI_SNAPSHOTS"] else { throw XCTSkip("Opt-in owner layout proofs") }
        destination = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defaults.set(true, forKey: "onboarding.complete")
        defaults.set(true, forKey: "orchestrator.sidebarHintDismissed")
        ClaudeConnection.shared.accept(ClaudeCLIStatus(path: URL(fileURLWithPath: "/fixture/bin/claude"), loggedIn: true, verifiedAt: Date()))
        let store = try makeStore(fixture: "3", missions: true)
        let vm = DashboardViewModel(), slack = SlackWebModel(), setup = SetupModel()
        let previous = ThemeStore.shared.selected
        ThemeStore.shared.selected = .dusk
        defer { ThemeStore.shared.selected = previous; ModuleLayoutStore.shared.reset() }
        for isDark in [false, true] {
            dark = isDark
            for size in [CGSize(width: 1920, height: 1080), CGSize(width: 1512, height: 982)] {
                for preset in [ModulePreset.default, .comms] {
                    ModuleLayoutStore.shared.apply(preset)
                    let window = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm), size: size, titled: true)
                    let workspace = try XCTUnwrap(descendants(window.contentView!).compactMap { $0 as? ModuleWorkspaceView }.first)
                    XCTAssertEqual(ModuleLayoutStore.shared.layout.columns, ModuleLayout.preset(preset).columns)
                    for id in ModuleID.allCases {
                        XCTAssertEqual(workspace.modules[id]?.isHidden, ModuleLayout.preset(preset).hidden.contains(id))
                    }
                    try await capture(window, surface: "owner-" + slug(preset.rawValue), size: size, fixture: "Shipping owner preset with public offline web placeholders")
                    dispose(window)
                }
            }
        }
    }

    /// Focused layout review; generic fixtures and the existing native capture path only.
    func testLayoutReview() async throws {
        guard let path = ProcessInfo.processInfo.environment["PULSAR_UI_SNAPSHOTS"], !path.isEmpty else {
            throw XCTSkip("Set PULSAR_UI_SNAPSHOTS for the layout review")
        }
        let baseline = ProcessInfo.processInfo.environment["PULSAR_LAYOUT_REVIEW_BASELINE"] == "1"
        destination = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: UISnapshotMode.isolatedHome, withIntermediateDirectories: true)
        _ = NSApplication.shared
        defaults.set(true, forKey: "onboarding.complete")
        defaults.set(true, forKey: "orchestrator.sidebarHintDismissed")
        defaults.set(false, forKey: NativeChatSettings.fallbackKey)
        SetupStatus.snapshotValue = try await FakeCLIRunner(connected: true).readStatus()
        ClaudeConnection.shared.accept(UISnapshotMode.connectionStatus())
        let modules = ModuleLayoutStore.shared
        let previousTheme = ThemeStore.shared.selected
        let vm = DashboardViewModel()
        vm.connectionStatus = .connected
        seedSpeech(vm)
        let store = try makeStore(fixture: "3", missions: true)
        let asks = Array(fixtureAsks().prefix(5))
        let inboxDirectory = UISnapshotMode.isolatedHome.appendingPathComponent(".claude/pulsar")
        try FileManager.default.createDirectory(at: inboxDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(InboxDocument(schema: 2, updatedAt: asks[0].updatedAt, asks: asks))
            .write(to: inboxDirectory.appendingPathComponent("asks.json"))
        AnswerInbox.shared.installUISnapshot(InboxSnapshot(asks: asks))
        NativeChatModel.shared.installUISnapshot([
            ChatEntry(kind: .user, text: "Review the garden planner and notebook export."),
            ChatEntry(kind: .assistant, text: "Three sessions are running. The designer is comparing palettes while the export agent builds the archive."),
            ChatEntry(kind: .user, text: "What needs a decision before the next pass?"),
            ChatEntry(kind: .assistant, text: "Five questions are waiting in Missions. Choose a palette first, then review the card layout. A read permission is also pending.")
        ])
        PermissionCenter.shared.installUISnapshot([PermissionPrompt(id: "layout-permission", session: "fixture-0",
            name: "Read sample project notes", tool: "Read", command: "/sample/workspace/notes.md",
            project: "/sample/workspace", input: Data("{}".utf8), hosted: true)])
        var math = HealthMath()
        for second in stride(from: 0, through: 598, by: 2) {
            SystemHealthModel.shared.snapshot = math.ingest(HealthRawReading(time: Double(second), processes: [
                ProcessReading(pid: 100, parent: 1, name: "Pulsar", identity: "fixture", cpuNanoseconds: UInt64(second) * 8_000_000, footprint: 240_000_000),
                ProcessReading(pid: 200, parent: 1, name: "claude", identity: "fixture", cpuNanoseconds: UInt64(second) * 400_000_000, footprint: 680_000_000)],
                hostTicks: [UInt64(second * 20), UInt64(second * 8), UInt64(second * 72), 0],
                memoryUsed: 9_400_000_000, pressure: 1, swapUsed: 128_000_000, gpu: 18,
                thermal: "Nominal", diskFree: 240_000_000_000, battery: 84, power: "AC Power"), pulsarPID: 100, owners: [200: "fixture-0"])
        }
        let slack = SlackWebModel(), setup = SetupModel()
        var rows: [String] = []
        var failures: [String] = []
        defer {
            for window in mountedWindows.reversed() { dispose(window) }
            PermissionCenter.shared.installUISnapshot([])
            LiveSessionStore.shared.installUISnapshot(LiveSessionsSnapshot())
            modules.apply(.default)
            ThemeStore.shared.selected = previousTheme
            reviewTheme = nil
            try? FileManager.default.removeItem(at: UISnapshotMode.isolatedHome)
            defaults.removePersistentDomain(forName: "Pulsar.UISnapshots.\(ProcessInfo.processInfo.processIdentifier)")
            let intro = """
            # Pulsar layout review — \(baseline ? "previous layout, matching themes" : "after")

            \(rows.count) captures; \(failures.count) failures. Release XCTest, transparent OffscreenTestWindow, 1 pixel per point.
            One generic fixture: three live root sessions, nested sub-agents, five open inbox asks with choices,
            pending Read permission, four chat turns, six transcript lines, fixed System Health history and native Slack offline placeholder.
            \(baseline ? "Frozen previous layout geometry, re-rendered with current shipping content and fixes. Original before/ captures remain preserved." : "Shipping built-ins from DECISION.md, with no harness overrides to arrangement, visibility, collapse or geometry.")
            Desktop: 1280 x 800, 1512 x 945, 1728 x 1080.
            \(baseline ? "Narrow: the original unsupported 760 x 900 composition, with equal-height rows and no minimum heights." : "Narrow: 760 x 900 (same viewport as before), plus 760 x 1512 for all headers. Below 900 points, the native workspace scrolls vertically; Needs you >= 420 and Orchestrator >= 440 points.")
            Dusk dark, Ember light, Glacier light; comparisons use the same rendered theme in both halves.
            Narrow frame coordinates describe the scroll document; rows beyond the viewport are reachable by scrolling.
            Frames below come from `ModuleWorkspaceView.frames(layout:size:)`, transformed to PNG coordinates,
            with origin at the top left; units are pixels (x,y,w,h), rounded to two decimals. Native toolbar is included.

            | File | Visible modules and model frames (x,y,w,h) |
            | --- | --- |
            """
            try? (intro + "\n" + rows.joined(separator: "\n") + "\n\nFailures: " + (failures.isEmpty ? "none" : failures.joined(separator: "; ")) + "\n")
                .write(to: destination.appendingPathComponent("INDEX.md"), atomically: true, encoding: .utf8)
        }
        for (theme, isDark) in [(ColourTheme.dusk, true), (.ember, false), (.glacier, false)] {
            dark = isDark
            reviewTheme = theme
            ThemeStore.shared.selected = theme
            let matrix = ModulePreset.allCases.flatMap { preset in
                [1280.0, 1512, 1728].map { (preset, CGSize(width: $0, height: $0 * 0.625), false) }
            } + [(.default, CGSize(width: 760, height: 900), true)]
                + (baseline ? [] : [(.default, CGSize(width: 760, height: 1512), true)])
            for (preset, size, narrow) in matrix {
                modules.apply(preset)
                if baseline { for id in ModuleID.allCases { modules.reveal(id) } }
                let surface = "layout-" + (narrow ? (size.height == 1512 ? "single-column-full" : "single-column") : slug(preset.rawValue))
                let name = "\(surface)-\(Int(size.width))-\(appearance).png"
                do {
                    let window = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm), size: size, titled: true)
                    let workspace = try XCTUnwrap(descendants(window.contentView!).compactMap { $0 as? ModuleWorkspaceView }.first)
                    var geometry = ModuleWorkspaceView.frames(layout: modules.layout, size: workspace.bounds.size)
                    var coordinateView: NSView = workspace
                    if baseline {
                        // These are the pre-preset-change columns, with Cast expanded and
                        // Health revealed exactly as in the preserved before/ review.
                        let previous: ModuleLayout
                        switch preset {
                        case .default: previous = ModuleLayout(columns: [[.missions, .cast], [.chat], [.map, .slack, .systemHealth]], widths: [0.23, 0.49, 0.28])
                        case .comms: previous = .preset(.comms)
                        case .mapFocus: previous = ModuleLayout(columns: [[.missions, .cast], [.map], [.chat, .slack, .systemHealth]], widths: [0.22, 0.54, 0.24])
                        }
                        var layout = previous
                        layout.hidden = []
                        let container = NSView(frame: CGRect(origin: .zero, size: workspace.enclosingScrollView!.contentSize))
                        let parent = try XCTUnwrap(workspace.superview)
                        workspace.removeFromSuperview(); parent.addSubview(container)
                        if narrow {
                            layout.columns = [[.missions, .chat, .map, .cast, .slack, .systemHealth], [], []]
                            layout.widths = [1, 0, 0]
                        }
                        let geometrySize = CGSize(width: container.bounds.width + (narrow ? 16 : 0), height: container.bounds.height)
                        geometry = ModuleWorkspaceView.frames(layout: layout, size: geometrySize)
                        for id in ModuleID.allCases {
                            let module = try XCTUnwrap(workspace.modules[id])
                            module.removeFromSuperview(); container.addSubview(module)
                            let rect = try XCTUnwrap(geometry.modules[id])
                            module.frame = CGRect(x: rect.minX, y: container.bounds.height - rect.maxY, width: rect.width, height: rect.height)
                            module.isHidden = false; module.setContentVisible(true)
                            module.layoutSubtreeIfNeeded()
                        }
                        coordinateView = container
                        try await settle(window)
                    } else if narrow {
                        XCTAssertTrue(workspace.isNarrow)
                        XCTAssertGreaterThanOrEqual(workspace.modules[.missions]!.frame.height, 420)
                        XCTAssertGreaterThanOrEqual(workspace.modules[.chat]!.frame.height, 440)
                        if size.height == 900 { XCTAssertTrue(workspace.enclosingScrollView!.hasVerticalScroller) }
                    }
                    if !baseline, !narrow, preset == .mapFocus {
                        let map = try XCTUnwrap(workspace.modules[.map])
                        XCTAssertEqual(descendants(map).filter { $0 is LiveMapInput.InputView }.count, 1, "Map focus must render the graph at \(Int(size.width))")
                    }
                    let before = entries.count
                    try await capture(window, surface: surface, size: size, fixture: "Rich generic layout review")
                    guard entries.count == before + 1 else { throw ContentError(message: "Capture omitted") }
                    let rasterView = try XCTUnwrap(window.contentView?.superview)
                    let frames = ModuleID.allCases.compactMap { id -> String? in
                        guard let rect = geometry.modules[id] else { return nil }
                        let local = baseline ? CGRect(x: rect.minX, y: coordinateView.bounds.height - rect.maxY, width: rect.width, height: rect.height) : rect
                        let converted = coordinateView.convert(local, to: rasterView)
                        let y = rasterView.isFlipped ? converted.minY : rasterView.bounds.height - converted.maxY
                        return String(format: "%@ (%.2f,%.2f,%.2f,%.2f)", id.title, converted.minX, y, converted.width, converted.height)
                    }
                    rows.append("| [\(name)](\(name)) | " + frames.joined(separator: "; ") + " |")
                    dispose(window)
                } catch {
                    failures.append(name + ": " + error.localizedDescription)
                    XCTFail("\(name): \(error)")
                }
            }
        }
        XCTAssertEqual(rows.count, 3 * (ModulePreset.allCases.count * 3 + (baseline ? 1 : 2)))
    }

    /// Opt-in before/after pictures of the Command Centre window: PULSAR_LOOP_SHOTS=1 PULSAR_UI_SNAPSHOTS=<folder>.
    /// Default and Map focus presets at 1280 and at the 480 minimum window width.
    func testLoopShots() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PULSAR_LOOP_SHOTS"] == "1", let path = env["PULSAR_UI_SNAPSHOTS"], !path.isEmpty else { throw XCTSkip("opt-in") }
        destination = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: UISnapshotMode.isolatedHome, withIntermediateDirectories: true)
        defer {
            ModuleLayoutStore.shared.apply(.default)
            defaults.removePersistentDomain(forName: "Pulsar.UISnapshots.\(ProcessInfo.processInfo.processIdentifier)")
            try? FileManager.default.removeItem(at: UISnapshotMode.isolatedHome)
        }
        _ = NSApplication.shared
        defaults.set(true, forKey: "onboarding.complete")
        defaults.set(true, forKey: "orchestrator.sidebarHintDismissed")
        SetupStatus.snapshotValue = try await FakeCLIRunner(connected: true).readStatus()
        ClaudeConnection.shared.accept(ClaudeCLIStatus(path: URL(fileURLWithPath: "/fixture/bin/claude"), loggedIn: true, verifiedAt: Date()))
        let vm = DashboardViewModel()
        let store = try makeStore(fixture: "8x3", missions: true)
        let slack = SlackWebModel(), setup = SetupModel()
        let modules = ModuleLayoutStore.shared
        for size in [CGSize(width: 1280, height: 800), CGSize(width: 480, height: 800)] {
            for preset in [ModulePreset.default, .mapFocus] {
                modules.apply(preset)
                modules.hide(.slack)
                let window = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm), size: size, titled: true)
                try await settle(window)
                try await capture(window, surface: "loop-" + slug(preset.rawValue), size: size, fixture: "Loop review; fixture 8x3; Slack hidden")
                dispose(window)
            }
        }
    }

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
        let previousTheme = ThemeStore.shared.selected
        defer { ThemeStore.shared.selected = previousTheme }
        ThemeStore.shared.selected = .dusk
        _ = NSApplication.shared
        try await captureNativeModuleWorkspace()
    }

    /// All presets retain the shipping native Orchestrator; Slack can be hidden independently.
    private func captureNativeModuleWorkspace() async throws {
        defer { ModuleLayoutStore.shared.apply(.default) }
        defaults.set(true, forKey: "onboarding.complete")
        defaults.set(true, forKey: "orchestrator.sidebarHintDismissed")
        SetupStatus.snapshotValue = try await FakeCLIRunner(connected: true).readStatus()
        ClaudeConnection.shared.accept(ClaudeCLIStatus(path: URL(fileURLWithPath: "/fixture/bin/claude"), loggedIn: true, verifiedAt: Date()))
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
        AnswerInbox.shared.installUISnapshot(await AnswerInbox.shared.outbox.load())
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
            for size in sizes {
                for preset in ModulePreset.allCases {
                    modules.apply(preset)
                    let window = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm), size: size, titled: true)
                    let workspace = try XCTUnwrap(descendants(window.contentView!).compactMap { $0 as? ModuleWorkspaceView }.first)
                    XCTAssertEqual(modules.layout, .preset(preset))
                    for id in [ModuleID.missions, .chat, .map, .slack] {
                        XCTAssertEqual(try XCTUnwrap(workspace.modules[id]).isHidden, modules.layout.hidden.contains(id))
                        if !modules.layout.hidden.contains(id) { XCTAssertGreaterThan(try XCTUnwrap(workspace.modules[id]).frame.width, 180) }
                    }
                    try await capture(window, surface: "modules-preset-" + slug(preset.rawValue), size: size, fixture: "All shipping modules; preset " + preset.rawValue)
                    if preset == .default && size.width == 1280 {
                        try await capture(window, surface: "modules-default", size: size, fixture: "Shipping Default preset; public fixture")
                    }
                    modules.hide(.slack)
                    try await settle(window)
                    try await capture(window, surface: "modules-native-preset-" + slug(preset.rawValue), size: size,
                        fixture: "Preset " + preset.rawValue + "; Slack web module explicitly hidden; native Missions, CLI chat, map and cast")
                    modules.restore(.slack)
                    dispose(window)
                }
            }
            modules.apply(.default)
            let questionSize = CGSize(width: 1280, height: 800)
            let question = try await mount(AnswerInboxView(initialAskID: "sample-ask-8"), size: questionSize, titled: true)
            try await capture(question, surface: "missions-question-full", size: questionSize,
                fixture: "Last decision shown inline; complete question, radio choices and Send action; normal 1280 workspace")
            dispose(question)
            modules.apply(.default); modules.hide(.slack)
            let size = CGSize(width: 1280, height: 800)
            let window = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm), size: size, titled: true)
            try await capture(window, surface: "modules-native-default", size: size, fixture: "Default; native Orchestrator visible; Slack explicitly hidden")
            modules.hide(.chat)
            try await settle(window)
            try await capture(window, surface: "modules-hidden-orchestrator", size: size,
                fixture: "Orchestrator deliberately hidden; named Restore action fills its column")
            modules.restore(.chat)
            modules.toggleCollapse(.cast)
            try await settle(window)
            try await capture(window, surface: "modules-native-cast", size: size, fixture: "Cast + transcript opened in its existing column")
            let workspace = try XCTUnwrap(descendants(window.contentView!).compactMap { $0 as? ModuleWorkspaceView }.first)
            let missionModule = try XCTUnwrap(workspace.modules[.missions])
            let castModule = try XCTUnwrap(workspace.modules[.cast])
            XCTAssertFalse(missionModule.frame.intersects(castModule.frame), "Missions and Cast must have independent bounds")
            let decisionScroll = try XCTUnwrap(descendants(missionModule.content).compactMap { $0 as? NSScrollView }
                .max { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) })
            if let document = decisionScroll.documentView {
                let end = max(0, document.bounds.height - decisionScroll.contentView.bounds.height)
                decisionScroll.contentView.scroll(to: CGPoint(x: 0, y: document.isFlipped ? end : 0))
                decisionScroll.reflectScrolledClipView(decisionScroll.contentView)
                try await settle(window)
                try await capture(window, surface: "cast-decisions-end", size: size,
                    fixture: "Independent Missions scroll at bottom while Cast stays expanded; work log rows")
            }
            NotificationCenter.default.post(name: AnswerInboxView.focusWaiting, object: "sample-ask-1")
            try await settle(window)
            let originalSessions = LiveSessionStore.shared.snapshot
            var wrappedSessions = originalSessions
            if let index = wrappedSessions.sessions.firstIndex(where: { $0.parentId == nil }) {
                wrappedSessions.sessions[index].title = "Garden planner spring review"
            }
            LiveSessionStore.shared.installUISnapshot(wrappedSessions)
            // Reuse the shipping window: this also proves live switching keeps native hosts mounted.
            let workspaceBefore = try XCTUnwrap(descendants(window.contentView!).compactMap { $0 as? ModuleWorkspaceView }.first)
            let hostsBefore = workspaceBefore.modules.mapValues { ObjectIdentifier($0.content) }
            for theme in ColourTheme.allCases {
                ThemeStore.shared.selected = theme
                try await settle(window)
                try await capture(window, surface: "theme-\(theme.rawValue)", size: size,
                    fixture: "\(theme.name); retained native workspace + cast; isolated sample inbox; web modules hidden")
                XCTAssertEqual(workspaceBefore.modules.mapValues { ObjectIdentifier($0.content) }, hostsBefore)
            }
            ThemeStore.shared.selected = .dusk
            try await settle(window)
            modules.expand(.map)
            try await settle(window)
            XCTAssertEqual(workspace.modules[.map]?.frame, workspace.bounds.insetBy(dx: 8, dy: 8))
            try await capture(window, surface: "modules-native-expanded-map", size: size,
                fixture: "Same retained native map expanded; Garden planner spring review wraps across two title lines")
            modules.expand(nil)
            dispose(window)
            LiveSessionStore.shared.installUISnapshot(originalSessions)
            modules.apply(.mapFocus)
            let mapSize = CGSize(width: 1440, height: 900)
            let mapWindow = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm), size: mapSize, titled: true)
            for theme in ColourTheme.allCases {
                ThemeStore.shared.selected = theme
                try await settle(mapWindow)
                try await capture(mapWindow, surface: "map-theme-\(theme.rawValue)", size: mapSize,
                    fixture: "Map focus; same live scene at Fit; bounded sectors, named members and non-colour waiting state")
            }
            dispose(mapWindow)
            ThemeStore.shared.selected = .dusk
            let updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil).updater
            let settingsSize = framedSize(content: CGSize(width: 760, height: 680))
            for (section, name) in [(SettingsSection.general, "general"), (.accounts, "accounts"), (.voice, "voice-push-to-talk"), (.providers, "models-providers"), (.panels, "panels"), (.setup, "setup"), (.advanced, "advanced")] {
                SettingsWindowAction.shared.section = section
                let settings = try await mount(SettingsView(viewModel: vm, updater: updater, store: store), size: settingsSize, titled: true)
                settings.title = "Settings"
                try await captureVerticalSegments(settings, surface: "settings-window-" + name, size: settingsSize,
                    fixture: "Shipping Settings window; section " + name)
                dispose(settings)
            }
            SettingsWindowAction.shared.section = .general

        }
        let themeEntries = entries.filter { $0.surface.hasPrefix("theme-") }
        XCTAssertEqual(Set(themeEntries.map(\.name)).count, 20)
        try themeEntries.map { $0.name }.sorted().joined(separator: "\n").appending("\n")
            .write(to: destination.appendingPathComponent("THEMES.txt"), atomically: true, encoding: .utf8)
        print("NATIVE_MODULE_SNAPSHOTS: \(entries.count) at \(destination.path)")
    }

    private func captureWaveBStates() async throws {
        let vm = DashboardViewModel()
        let slack = SlackWebModel(), setup = SetupModel()
        let modules = ModuleLayoutStore.shared
        let watch = ModelWatchService.shared
        let recovery = StallRecoveryService.shared
        let meeting = MeetingAutoMute(defaults: defaults, apply: { _ in })
        let permissions = PermissionCenter.shared
        let size = CGSize(width: 1280, height: 800)
        defer {
            watch.installUISnapshot(nil); recovery.installUISnapshot([])
            permissions.installUISnapshot([])
            modules.apply(.default)
        }
        for isDark in [false, true] {
            dark = isDark
            ClaudeConnection.shared.accept(UISnapshotMode.connectionStatus())
            let store = try makeStore(fixture: "3")
            modules.apply(.default); modules.hide(.slack)
            recovery.installUISnapshot([
                RecoveryCard(id: "sample-spinning", title: "Sample layout review", cause: .spinning,
                    detail: "Repeated read of the same sample file without progress. Detection only; no automatic nudge.",
                    stuck: false, canResume: false, canStop: false),
                RecoveryCard(id: "sample-stuck", title: "Sample archive export", cause: .hungTool,
                    detail: "Stuck · hung tool · Three recovery attempts failed. Ask Orchestrator to review.",
                    stuck: true, canResume: false)
            ])
            let needs = try await mount(AnswerInboxView(), size: size, titled: true)
            try await capture(needs, surface: "missions-recovery", size: size, fixture: "Recovery signals remain feed-only; no user action cards")
            dispose(needs)
            try await captureAttentionBadge("recovery", expected: 0, vm: vm, store: store)
            recovery.installUISnapshot([])

            let review = RoutingReview(home: UISnapshotMode.isolatedHome.appendingPathComponent("model-watch-fixture"))
            let policy = try RoutingPolicy.bundled(home: review.home)
            let proposal = try XCTUnwrap(review.makeProposal(policy: policy, skill: "# Sample delegation\n",
                catalogs: [.init(provider: .claude, models: ["claude-sonnet-99-1"], source: "Sample CLI model list")],
                outcomes: [], monthly: false))
            XCTAssertTrue(proposal.testsPassed)
            watch.installUISnapshot(proposal)
            let apply = try await mount(AnswerInboxView(), size: size, titled: true)
            try await capture(apply, surface: "missions-model-watch-apply", size: size, fixture: "Read-only generated routing proposal; Slack hidden; Apply never clicked")
            dispose(apply)
            try await captureAttentionBadge("model-watch", expected: 0, vm: vm, store: store)
            watch.installUISnapshot(nil)

            let artifact = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/artifact-stream.jsonl")
            let chat = NativeChatModel.shared
            chat.installUISnapshot([], phoneUnavailable: true)
            chat.receive(try Data(contentsOf: artifact))
            permissions.installUISnapshot([PermissionPrompt(id: "sample-permission", session: "fixture-0", name: "Sample permission request",
                tool: "Read", command: "/sample/workspace", project: "/sample", input: Data("{}".utf8), hosted: true)])
            modules.apply(.default); modules.hide(.slack)
            let inline = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm), size: size, titled: true)
            try await capture(inline, surface: "cli-chat-artifact-permission", size: size, fixture: "CLI artifact stream; permission evidence stays out of the chat and Missions")
            let workspace = try XCTUnwrap(descendants(inline.contentView!).compactMap { $0 as? ModuleWorkspaceView }.first)
            let chatModule = try XCTUnwrap(workspace.modules[.chat])
            let chatText = Self.visibleText(in: inline, roots: [chatModule])
            XCTAssertFalse(chatText.contains("permission:"), chatText)
            XCTAssertFalse(chatText.contains("review in needs you"), chatText)
            XCTAssertFalse(chatText.contains("allow once"), "Full permission decisions belong only in Needs you")
            XCTAssertFalse(chatText.contains("always allow"))
            XCTAssertTrue(chatText.contains("sample overview"), chatText)
            dispose(inline)
            let waiting = try await mount(AnswerInboxView(), size: size, titled: true)
            try await capture(waiting, surface: "missions-permission-waiting", size: size, fixture: "Permission feed alone creates no Missions row")
            dispose(waiting)
            try await captureAttentionBadge("permission", expected: 0, vm: vm, store: store)
            permissions.installUISnapshot([])

            // Expire a real request through the production timeout path. No CLI or network.
            let expiredCenter = PermissionCenter(home: UISnapshotMode.isolatedHome, timeout: 1_000_000)
            let request = try JSONSerialization.data(withJSONObject: ["session": "sample-expired-session",
                "name": "Sample expired permission", "cwd": "/sample", "tool_name": "Read",
                "input": ["file_path": "/sample/workspace"], "account": "Work"])
            var timeoutResponse: Data?
            _ = expiredCenter.enqueue(request) { timeoutResponse = $0 }
            let deadline = Date().addingTimeInterval(2)
            while timeoutResponse == nil && Date() < deadline { try await SafeSleep.sleep(.milliseconds(10)) }
            let expired = try XCTUnwrap(expiredCenter.prompts.first)
            XCTAssertEqual(expired.state, "timeout")
            XCTAssertTrue(expiredCenter.pending.isEmpty)
            let response = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(timeoutResponse)) as? [String: Any])
            XCTAssertEqual(response["behavior"] as? String, "deny")
            progress("permission timeout verified: denied; pending=0; expired card")
            let expiredWindow = try await mount(VStack {
                PermissionCard(prompt: expired, center: expiredCenter).frame(maxWidth: 520)
            }.padding(24), size: size, titled: true)
            try await capture(expiredWindow, surface: "permission-expired", size: size,
                fixture: "Production permission timeout; denial verified; no active approval controls")
            dispose(expiredWindow)

            recovery.installUISnapshot(try await failedRecoveryCards())
            modules.apply(.default); modules.hide(.slack)
            let failed = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm), size: size, titled: true)
            try await capture(failed, surface: "recovery-failed", size: size,
                fixture: "Production recovery engine after exactly three failed resumes; injected runner, no process launched")
            dispose(failed)
            recovery.installUISnapshot([])

            meeting.update(MeetingSignals(microphone: true))
            XCTAssertTrue(meeting.isMuted)
            let statusSize = CGSize(width: 360, height: 44)
            let status = try await mount(MenuBarLabel(viewModel: vm, store: store, meeting: meeting), size: statusSize)
            try await capture(status, surface: "meeting-muted-menubar", size: statusSize, fixture: "Generic microphone-in-use signal; no device inspection")
            dispose(status)
            modules.apply(.default); modules.reveal(.cast); modules.hide(.slack); modules.hide(.missions)
            vm.playback.recordMeetingLine(id: "sample-muted-line", text: "The sample review is ready in text while you are in a meeting.",
                category: "nova", session: "Garden planner", sessionRef: "fixture-0")
            let stage = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm, meeting: meeting), size: size, titled: true)
            try await capture(stage, surface: "meeting-muted-cast", size: size,
                fixture: "Same injected meeting controller as menu bar; Missions hidden to give Cast its full column; muted status and text transcript")
            dispose(stage)
        }
    }

    private actor FailedResumeRunner: ClaudeCLIRunning {
        var calls = 0
        func run(executable: URL, arguments: [String], cwd: URL?, timeout: TimeInterval, environment: [String: String]) async -> ClaudeCLIOutput {
            calls += 1
            return ClaudeCLIOutput(status: 1, output: "Sample resume failure")
        }
        func start(executable: URL, arguments: [String], cwd: URL, log: URL, environment: [String: String]) async -> ClaudeCLIOutput {
            XCTFail("Recovery must never start a session")
            return ClaudeCLIOutput(status: 127, output: "Not permitted")
        }
    }

    private func failedRecoveryCards() async throws -> [RecoveryCard] {
        let home = UISnapshotMode.isolatedHome.appendingPathComponent("failed-recovery-" + UUID().uuidString)
        let binary = home.appendingPathComponent("bin/claude")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let runner = FailedResumeRunner()
        let cli = ClaudeCLI(resolver: ClaudeCLIResolver(home: home, path: binary.deletingLastPathComponent().path), runner: runner)
        let engine = StallRecovery(home: home, cli: cli, timeout: 2, eligibilityWindow: 3600, enabled: { true },
            table: { [RecoveryProcess(pid: 100, parent: 1, identity: "sample-cli", cpu: 0)] }, terminate: { _ in
            XCTFail("Fixture must never terminate a process"); return false
        })
        let now = Date(), id = "11111111-2222-4333-8444-555555555555"
        var evidence = SessionRecoveryEvidence(); evidence.unfinishedPlan = true; evidence.turnEnded = true
        evidence.openTools = ["sample-pending-tool"]; evidence.cwd = home.path
        evidence.lastGrowthAt = now.addingTimeInterval(-1000)
        var session = LiveSession(id: id, cliSessionId: id, title: "Sample archive export",
            startedAt: now.addingTimeInterval(-2000), lastActivityAt: now.addingTimeInterval(-1000))
        session.state = .thinking; session.cliPID = 100; session.recoveryEvidence = evidence
        // Establish an unchanged CPU sample before testing the idle timeout.
        await engine.tick(sessions: [session], launched: [id], now: now.addingTimeInterval(-3))
        await engine.waitForRecoveries()
        for offset in [0.0, 900, 1800, 2700] {
            await engine.tick(sessions: [session], launched: [id], now: now.addingTimeInterval(offset))
            await engine.waitForRecoveries()
        }
        let calls = await runner.calls
        XCTAssertEqual(calls, 3)
        let cards = await engine.cards
        XCTAssertEqual(cards.count, 1)
        XCTAssertTrue(try XCTUnwrap(cards.first).stuck)
        XCTAssertFalse(try XCTUnwrap(cards.first).canResume)
        progress("failed recovery verified: resumes=\(calls); Stuck=true; canResume=false")
        return cards
    }

    private func captureAttentionBadge(_ state: String, expected: Int, vm: DashboardViewModel, store: AgentMapStore) async throws {
        let size = CGSize(width: 360, height: 44)
        let window = try await mount(MenuBarLabel(viewModel: vm, store: store), size: size)
        if expected > 0 { XCTAssertTrue(Self.visibleText(in: window).contains("\(expected)")) }
        else { XCTAssertEqual(AnswerInbox.shared.snapshot.attentionCount(LiveSessionStore.shared.snapshot), 0) }
        try await capture(window, surface: "menubar-badge-" + state, size: size,
            fixture: "Same actionable " + state + " cards as Missions; expected attention count \(expected)")
        dispose(window)
    }

    func testCompactMapHotfixProof() async throws {
        guard UISnapshotMode.enabled, let path = ProcessInfo.processInfo.environment["PULSAR_COMPACT_MAP_PROOF"] else {
            throw XCTSkip("Opt-in compact map screenshots")
        }
        destination = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let now = Date()
        LiveSessionStore.shared.installUISnapshot(CompactMapFixture.snapshot(now: now))
        AnswerInbox.shared.installUISnapshot(.init(asks: [CompactMapFixture.ask(now: now)]))
        defer { LiveSessionStore.shared.installUISnapshot(.init()); AnswerInbox.shared.installUISnapshot(.init()) }
        for isDark in [false, true] {
            dark = isDark
            for width: CGFloat in [530, 260] {
                let size = CGSize(width: width, height: 320)
                let window = try await mount(LiveMapView(flow: .init(), metadata: .init(), visible: true, open: { _ in }), size: size)
                let text = Self.visibleText(in: window)
                XCTAssertTrue(text.contains("sample task 00"), text)
                XCTAssertTrue(text.contains("31 sessions · 2 agents"), text)
                for absent in ["stale sample", "waiting on you", "agent details"] { XCTAssertFalse(text.contains(absent), text) }
                try await capture(window, surface: "compact-map", size: size,
                    fixture: "31 working sessions + two in-process sub-agents; four old waiting rows (48800/2561/2303/1379m), expired work and idle rows excluded; actual shipping compact list")
                dispose(window)
            }
        }
        let inventory = """
        # Compact map hotfix proof

        Shipping LiveMapView, release configuration, transparent OffscreenTestWindow.
        530pt matches the reported column (approximately x100–630). 260pt additionally
        tests a narrower column. All captures are 320pt high. Public fixtures only.
        Input: 31 working sessions, two working sub-agents, four old waiting sessions,
        expired working and idle sessions. Output: 31 sessions · 2 agents; no detail
        panel, stale or waiting rows. The count chip and freshness footer remain inside
        the module. Separate native tests exercise clicks, Esc, close and resizing.

        - [Light, reported width](compact-map-light-530.png)
        - [Dark, reported width](compact-map-dark-530.png)
        - [Light, extra narrow](compact-map-light-260.png)
        - [Dark, extra narrow](compact-map-dark-260.png)
        """
        try inventory.write(to: destination.appendingPathComponent("COMPACT-INDEX.md"), atomically: true, encoding: .utf8)
    }

    /// One agent in each live-map state, as stills. Fixture-driven; public sample titles only.
    /// PULSAR_STATE_SHOTS_PHASE=before names the run from origin/main, where working agents drew grey.
    func testMapStatusStateShots() async throws {
        guard ProcessInfo.processInfo.environment["PULSAR_STATE_SHOTS"] == "1",
              let path = ProcessInfo.processInfo.environment["PULSAR_UI_SNAPSHOTS"], !path.isEmpty else {
            throw XCTSkip("Set PULSAR_STATE_SHOTS=1 and PULSAR_UI_SNAPSHOTS to capture map states")
        }
        let phase = ProcessInfo.processInfo.environment["PULSAR_STATE_SHOTS_PHASE"] ?? "after"
        destination = URL(fileURLWithPath: path).appendingPathComponent("map-states")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        _ = NSApplication.shared
        dark = false
        let now = Date()
        func row(_ id: String, _ title: String, _ drone: String, _ state: LiveSession.State, quiet: TimeInterval) -> LiveSession {
            var row = LiveSession(id: id, title: title, droneCategory: drone, state: state, startedAt: now.addingTimeInterval(-3600),
                                  lastActivityAt: now.addingTimeInterval(-quiet), isRunning: true, live: true)
            row.status = title
            return row
        }
        func bash(_ id: String, _ title: String, _ drone: String, _ command: String, quiet: TimeInterval) -> LiveSession {
            var r = row(id, title, drone, .tool, quiet: quiet)
            r.tool = "Bash"; r.pendingToolCall = LiveSession.ToolCall(tool: "Bash", input: ["command": command]); r.lastAction = "Running " + command
            return r
        }
        var seat = row("seat", "Orchestrator", "pulsar", .tool, quiet: 0); seat.recoverySeat = "orchestrator"; seat.processBusy = true
        let thinking = row("thinking", "Thinking: draft the guide", "nova", .thinking, quiet: 20)
        let build = bash("build", "Build: quiet for 10 min", "voyager", "bash scripts/build.sh", quiet: 600)
        let tests = bash("tests", "Tests: full suite", "sentinel", "swift test", quiet: 180)
        let lead = row("lead", "Lead: waiting on helpers", "atlas", .waiting_on_user, quiet: 600)
        let helpers = ["Check the parser", "Review the copy", "Pull the figures"].enumerated().map { index, task -> LiveSession in
            var agent = row("lead/agent-\(index)", task, ["iris", "echo", "vector"][index], .thinking, quiet: 15)
            agent.parentId = "lead"; agent.taskBrief = task
            return agent
        }
        var monitor = row("monitor", "Watch: CI checks", "meridian", .tool, quiet: 1200)
        monitor.tool = "Monitor"; monitor.pendingToolCall = LiveSession.ToolCall(tool: "Monitor")
        let speaking = row("speaking", "Speaking: status line", "nebula", .thinking, quiet: 40)
        var needs = row("needs", "Needs you: approve the plan", "echo", .waiting_on_user, quiet: 300)
        needs.desktopNeedsUser = true; needs.desktopQuestion = true
        let blocked = row("blocked", "Blocked: permission denied", "vector", .waiting_on_user, quiet: 900)
        var stalled = row("stalled", "Stalled: open turn", "iris", .thinking, quiet: 720); stalled.processBusy = false
        var done = row("done", "Done: report sent", "nova", .ended, quiet: 5); done.lastTurnEndedAt = now.addingTimeInterval(-5)
        var stopped = row("stopped", "Stopped: cancelled run", "sentinel", .waiting_on_user, quiet: 900)
        stopped.recoveryEvidence = SessionRecoveryEvidence(intentionallyStopped: true)
        let idle = row("idle", "Idle: at its prompt", "voyager", .waiting_on_user, quiet: 900)
        let metadata = AgentMapSnapshot(sections: [AgentSection(id: "sample", name: "Sample", roots: [
            AgentNode(id: "blocked", title: "Blocked", depth: 0, role: .orchestrator, region: nil, state: .blocked, detail: "",
                      openPRs: 0, lastActivityAt: now.timeIntervalSince1970 * 1000, children: [])])])
        let portraits = Dictionary(uniqueKeysWithValues: DroneRegistry.drones.compactMap { drone in
            SharedFaceImageCache.shared.image(named: drone.portraitAsset).map { (drone.category, Image(nsImage: $0)) }
        })
        let cases: [(String, [LiveSession])] = [
            ("all", [seat, thinking, build, tests, lead] + helpers + [monitor, speaking, needs, blocked, stalled, done, stopped, idle]),
            ("running-command", [seat, build, tests]),
            ("waiting-on-helpers", [seat, lead] + helpers),
        ]
        for (name, rows) in cases {
            for size in [CGSize(width: 1280, height: 800), CGSize(width: 480, height: 800)] {
                var map = StackedMapView(rows: rows, byID: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) }), portraits: portraits,
                                         size: CGSize(width: size.width, height: size.height - StackedMapView.controlsHeight), stale: false,
                                         isSeat: { $0.id == "seat" }, ask: { _ in })
                map.metadata = metadata; map.waiting = ["needs"]; map.speaker = "speaking"; map.talking = "speaking"
                let window = try await mount(map, size: size)
                try await capture(window, surface: "map-states-\(phase)-\(name)", size: size,
                                  fixture: "Fixture rows, one per state; \(phase == "before" ? "origin/main" : "this branch")")
                dispose(window)
            }
        }
    }

    func testMapHotfixProof() async throws {
        guard let path = ProcessInfo.processInfo.environment["PULSAR_MAP_HOTFIX_PROOF"] else { throw XCTSkip("Opt-in hotfix screenshots") }
        destination = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        _ = NSApplication.shared
        ClaudeConnection.shared.accept(ClaudeCLIStatus(loggedIn: true, verifiedAt: Date()))
        defer { LiveSessionStore.shared.installUISnapshot(.init()) }
        for isDark in [false, true] {
            dark = isDark
            let store = try makeStore(fixture: "3", missions: true)
            var seed = LiveSessionStore.shared.snapshot
            if !seed.sessions.isEmpty { seed.sessions[0].state = .waiting_on_user }
            LiveSessionStore.shared.installUISnapshot(seed)
            let flow = await CommandCentreFixture.flow(store.snapshot, environment: [:])
            let size = CGSize(width: 1440, height: 900)
            let window = try await mount(LiveMapView(flow: flow, metadata: store.snapshot, missions: store.missions, visible: true, open: { _ in }), size: size)
            try await capture(window, surface: "hotfix-map", size: size, fixture: "Public three-session fixture; one waiting; shipping map")
            dispose(window)
        }
        let inventory = "# Map hotfix screenshots\n\nCaptured the shipping map in transparent OffscreenTestWindow at 1440 × 900. Public fixture: three sessions, one waiting, and working sub-agents.\n\n- [Light](hotfix-map-light-1440.png)\n- [Dark](hotfix-map-dark-1440.png)\n"
        try inventory.write(to: destination.appendingPathComponent("INDEX.md"), atomically: true, encoding: .utf8)
    }

    /// Map review matrix does not need WebKit services or any real accounts.
    /// Portrait keylines on the Agents panel, the live map and the speaking card, at review sizes.
    func testPortraitRingShots() async throws {
        guard ProcessInfo.processInfo.environment["PULSAR_RING_SHOTS"] == "1",
              let path = ProcessInfo.processInfo.environment["PULSAR_UI_SNAPSHOTS"], !path.isEmpty else {
            throw XCTSkip("Set PULSAR_RING_SHOTS=1 and PULSAR_UI_SNAPSHOTS to capture portrait rings")
        }
        destination = URL(fileURLWithPath: path).appendingPathComponent("portrait-rings")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: UISnapshotMode.isolatedHome, withIntermediateDirectories: true)
        defer {
            ModuleLayoutStore.shared.expand(nil)
            ModuleLayoutStore.shared.apply(.default)
            LiveSessionStore.shared.installUISnapshot(.init())
            try? FileManager.default.removeItem(at: UISnapshotMode.isolatedHome)
        }
        _ = NSApplication.shared
        dark = false
        defaults.set(true, forKey: "onboarding.complete")
        SetupStatus.snapshotValue = try await FakeCLIRunner(connected: true).readStatus()
        ClaudeConnection.shared.accept(ClaudeCLIStatus(path: URL(fileURLWithPath: "/fixture/bin/claude"), loggedIn: true, verifiedAt: Date()))
        let vm = DashboardViewModel()
        let now = Date()
        vm.playback.recentLines = [("nova", "The sample layout is ready for review."), ("nebula", "Portrait keylines now match the map."),
            ("voyager", "Three sample sessions are open."), ("sentinel", "Checks passed on the sample branch."),
            ("pulsar", "Everything is quiet for now.")].enumerated().map { index, line in
                PlaybackState.SpokenLine(timestamp: now.addingTimeInterval(Double(-index * 90)), category: line.0, text: line.1)
            }
        let store = try makeStore(fixture: "3", missions: true)
        let slack = SlackWebModel(), setup = SetupModel()
        let modules = ModuleLayoutStore.shared
        for size in [CGSize(width: 1280, height: 800), CGSize(width: 480, height: 800)] {
            modules.apply(.default)
            modules.expand(.cast)
            let window = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm), size: size, titled: true)
            try await capture(window, surface: "rings-agents", size: size, fixture: "Agents module expanded; five sample spoken lines")
            dispose(window)
            let flow = await CommandCentreFixture.flow(store.snapshot, environment: [:])
            let map = try await mount(LiveMapView(flow: flow, metadata: store.snapshot, missions: store.missions, visible: false, open: { _ in }), size: size)
            try await capture(map, surface: "rings-map", size: size, fixture: "PULSAR_CC_FIXTURE=3; shipping live map")
            dispose(map)
        }
        let playback = PlaybackState()
        let card = SpeakingCardModel()
        _ = card.update(playing: SpeakingCardModel.Line(id: "rings", category: "nebula", text: "Portrait keylines now match the live map.",
            sessionName: "Sample session", queued: 0), conditions: .init(enabled: true, appFrontmost: false, muted: false), now: now)
        let cardView = SpeakingCardView(model: card, playback: playback, lipSync: LipSyncEngine(), portraitManager: PortraitManager(), open: {}, dismiss: {})
        let cardSize = SpeakingCardController.measure(cardView)
        let cardWindow = try await mount(cardView, size: cardSize)
        try await capture(cardWindow, surface: "rings-speaking-card", size: cardSize, fixture: "Speaking card while the main window is closed")
        dispose(cardWindow)
        modules.expand(nil)
    }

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
        let fit = LiveMapTransform.fit(scene: scene, in: CGRect(origin: .zero, size: size))
        let anchor = scene.nodes.first { $0.id == "fixture-0" }!.centre
        for isDark in [false, true] {
            dark = isDark
            for (index, zoom) in [CGFloat(0.5), 1.5, 3].enumerated() {
                var transform = fit
                transform.zoom(zoom, at: fit.screen(anchor), fitScale: fit.scale)
                let window = try await mount(Canvas { context, dimensions in
                    LiveMapRenderer(scene: scene, rows: values, portraits: images, transform: transform,
                        selected: nil, focused: nil, stale: false, waiting: [], now: Date(), zoom: zoom).draw(context: &context, size: dimensions)
                }.background(DesignTokens.surfaceAlt)
                    .accessibilityLabel("Live map. \(rows.count) agents. Zoom \(zoom) times Fit."), size: size)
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
        var transform = LiveMapTransform.fit(scene: scene, in: CGRect(origin: .zero, size: size))
        func content() -> some View {
            Canvas { context, dimensions in
                LiveMapRenderer(scene: scene, rows: values, portraits: images, transform: transform,
                    selected: nil, focused: nil, stale: false, waiting: [], now: now).draw(context: &context, size: dimensions)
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

    /// Both connection states use the same Claude Code onboarding step.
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
        AnswerInbox.shared.installUISnapshot(InboxSnapshot(asks: missions ? fixtureAsks() : []))
        let workLog = WorkLogStore.shared.file, stamp = ISO8601DateFormatter().string(from: now)
        try FileManager.default.createDirectory(at: workLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        let rows: [[String: Any]] = [
            ["id": "palette", "title": "Sample palette", "state": "needs_you", "line": "Two options are ready", "updatedAt": stamp, "needs": "Which sample palette should the cards use?"],
            ["id": "export", "title": "Notebook export", "state": "working", "line": "Archiving the sample notes", "updatedAt": stamp]
        ]
        try JSONSerialization.data(withJSONObject: ["version": 1, "curatedAt": stamp, "rows": missions ? rows : []])
            .write(to: workLog, options: .atomic)
        WorkLogStore.shared.reload()
        NativeChatModel.shared.installUISnapshot(fixture == "0" ? [] : [
            ChatEntry(kind: .user, text: "Review the sample plan."),
            ChatEntry(kind: .assistant, text: "The sample plan is ready. " + UISnapshotWebPage.reviewSummary(snapshot: AnswerInbox.shared.snapshot, live: live, snoozed: AnswerInbox.shared.snoozed))
        ])
        return store
    }

    private func fixtureAsks() -> [InboxAsk] {
        let time = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-420))
        return (1...8).map { index in
            var ask = InboxAsk(id: "sample-ask-\(index)", version: 1, mission: "Sample project \(index)",
                question: index == 1 ? "Which sample palette should we use?" : "Which layout should we use for the sample cards?",
                kind: index == 3 ? .approve_outward : index == 2 ? .reply : .decision,
                options: ["Ocean", "Forest"], target: .init(cli_session_id: "fixture-0"),
                waiting_on: "user", since: time, state: .open, updatedAt: time)
            if index == 3 {
                ask.question = "Post this sample update to the project thread?"
                ask.action = .init(verb: .post, target: "#sample-project / thread-42")
                ask.preview = .init(text: "The sample layout is ready for review.", url: "https://example.com/preview",
                    sha256: InboxOutbox.hash("The sample layout is ready for review."))
            }
            if index == 8 { ask.question = "Before proceeding, should the sample cards use the compact layout with free docking labels or the wider layout with all labels visible?" }
            return ask
        }
    }

    private func captureInboxStates(store: AgentMapStore, slack: SlackWebModel, setup: SetupModel,
                                    vm: DashboardViewModel, size: CGSize) async throws {
        let inbox = AnswerInbox.shared
        let modules = ModuleLayoutStore.shared
        modules.hide(.slack)
        defer { modules.restore(.slack) }
        let cachedSessions = LiveSessionStore.shared.snapshot
        let asks = fixtureAsks()
        let first = try XCTUnwrap(asks.first)
        let time = ISO8601DateFormatter().string(from: Date())
        let answer = InboxAnswer(id: "00000000-0000-0000-0000-000000000001", ask_id: first.id,
            ask_version: first.version, kind: .answer, answer: "Ocean", idempotency_key: "sample-answer", created_at: time)
        defer {
            DaemonHealth.shared.failure = nil
            ClaudeConnection.shared.accept(UISnapshotMode.connectionStatus())
            inbox.installUISnapshot(InboxSnapshot(asks: asks))
        }
        for state in ["sent", "delivered", "refused-stale", "stale-data", "disconnected", "disconnected-empty", "daemon-down"] {
            var snapshot = InboxSnapshot(asks: state == "disconnected-empty" ? [] : [first])
            if ["sent", "delivered", "refused-stale"].contains(state) { snapshot.answers = [answer] }
            if state == "delivered" { snapshot.acks[answer.id] = InboxAck(id: answer.id, status: .delivered, at: time) }
            if state == "refused-stale" {
                snapshot.acks[answer.id] = InboxAck(id: answer.id, status: .stale, reason: "Ask changed; review the new version", at: time)
                snapshot.asks[0].version += 1
                snapshot.asks[0].question = "Post the revised sample update to the project thread?"
                snapshot.asks[0].kind = .approve_outward
                snapshot.asks[0].action = .init(verb: .post, target: "#sample-project / thread-42")
                let preview = "The revised sample layout is ready. Please review the updated spacing."
                snapshot.asks[0].preview = .init(text: preview, sha256: InboxOutbox.hash(preview))
            }
            if state == "stale-data" { snapshot.error = "Inbox source unavailable. Showing last readable asks." }
            inbox.installUISnapshot(snapshot)
            LiveSessionStore.shared.installUISnapshot(state == "disconnected-empty" ? LiveSessionsSnapshot() : cachedSessions)
            ClaudeConnection.shared.accept(UISnapshotMode.connectionStatus(connected: !state.hasPrefix("disconnected")))
            DaemonHealth.shared.failure = state == "daemon-down" ? "Daemon down. Local listener unavailable. Retry to restart." : nil
            let window = try await mount(AnswerInboxView(initialAskID: first.id, showCompleted: true), size: size, titled: true)
            defer { dispose(window) }
            try await capture(window, surface: "missions-" + state, size: size, fixture: "explicit inbox state: " + state + "; unrelated Slack module hidden")
        }
        DaemonHealth.shared.failure = nil
        ClaudeConnection.shared.accept(UISnapshotMode.connectionStatus())
        LiveSessionStore.shared.installUISnapshot(cachedSessions)
        let live = LiveSessionStore.shared.snapshot
        for state in ["stale", "failed"] {
            let retained = live.sessions.map { row in
                var row = row; row.lastActivityAt = Date().addingTimeInterval(-14 * 60); return row
            }
            LiveSessionStore.shared.installUISnapshot(LiveSessionsSnapshot(sessions: retained,
                readerError: state == "stale" ? "Session source unavailable. Showing last known work." : "Session reader failed. Check access and Retry."))
            let map = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm,
                initialTab: .commandCentre), size: size, titled: true)
            try await capture(map, surface: "command-centre-" + state, size: size, fixture: "map with retained sessions and reader " + state)
            dispose(map)
        }
        LiveSessionStore.shared.installUISnapshot(live)
        for state in ["failed", "interrupted"] {
            NativeChatModel.shared.installUISnapshot([ChatEntry(kind: .user, text: "Review the sample plan."),
                ChatEntry(kind: .notice, text: state == "failed" ? "Couldn’t start Claude Code. Check your connection in Settings." : "Interrupted. Send a message to resume.")])
            let chat = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm,
                initialTab: .chief), size: size, titled: true)
            try await capture(chat, surface: "orchestrator-" + state, size: size, fixture: "chat " + state + "; no transport")
            dispose(chat)
        }
        inbox.installUISnapshot(InboxSnapshot(asks: asks))
        NativeChatModel.shared.installUISnapshot([ChatEntry(kind: .user, text: "Review the sample plan.")])
        PermissionCenter.shared.installUISnapshot([
            PermissionPrompt(id: "fixture-permission", session: "fixture-0", name: "Sample permission request",
                tool: "Read", command: "/sample/workspace", project: "/sample", input: Data("{}".utf8), hosted: true)
        ])
        defer { PermissionCenter.shared.installUISnapshot([]) }
        let permission = try await mount(CommandCentreView(store: store, slack: slack, setup: setup, viewModel: vm,
            initialTab: .chief), size: size, titled: true)
        try await capture(permission, surface: "orchestrator-permission-waiting", size: size, fixture: "permission awaiting Allow once or Deny; no transport")
        dispose(permission)
    }

    private func seedSpeech(_ vm: DashboardViewModel) {
        let text = ["Reviewing the sample layout.", "The archive is ready.", "Checking card spacing.", "The labels are clearer.", "Comparing two palettes.", "The plan is ready."]
        let categories = ["pulsar", "nova", "nebula", "sentinel", "voyager", "echo"]
        vm.playback.recentLines = text.enumerated().map { i, line in
            PlaybackState.SpokenLine(id: "speech-\(i)", timestamp: Date().addingTimeInterval(Double(-i * 65)), category: categories[i], text: line)
        }
        vm.lipSync.start(voiceName: "Daniel", envelope: Array(repeating: 0.65, count: 12000))
        vm.playback.stage.playbackStarted(category: "pulsar", id: "speech-0", at: Date())
        vm.playback.audibleCategory = "pulsar"
        vm.playback.isPlaying = true
        vm.playback.currentId = "speech-0"
        vm.playback.currentAgentCategory = "pulsar"
        vm.playback.currentText = text[0]
        vm.playback.sessionName = "Garden planner"
        vm.playback.sessionRef = "fixture-0"
        vm.playback.currentType = "speak"
        vm.playback.queuedCount = 2
    }

    private func accessibilityLabels(_ object: AnyObject, depth: Int = 0) -> [String] {
        guard depth < 40 else { return [] }
        var labels: [String] = []
        if let label = object.accessibilityLabel?() { labels.append(label) }
        if let value = object as? NSObject, value.responds(to: NSSelectorFromString("accessibilityValue")),
           let text = value.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String { labels.append(text) }
        for child in object.accessibilityChildren?() ?? [] { labels += accessibilityLabels(child as AnyObject, depth: depth + 1) }
        return labels
    }

    private func framedSize(content: CGSize) -> CGSize {
        OffscreenTestWindow.frameRect(forContentRect: CGRect(origin: .zero, size: content),
                                      styleMask: [.titled, .closable]).size
    }

    private func mount<V: View>(_ view: V, size: CGSize, titled: Bool = false) async throws -> OffscreenTestWindow {
        progress("mount \(Int(size.width))x\(Int(size.height))")
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size),
            styleMask: titled ? [.titled, .closable, .miniaturizable, .resizable] : [.borderless], backing: .buffered, defer: false)
        mountedWindows.append(window)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.simulatedOcclusion = .visible
        let host = NSHostingView(rootView: view
            .defaultAppStorage(defaults)
            .environment(\.colorScheme, dark ? .dark : .light)
            .transaction { $0.disablesAnimations = true }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DesignTokens.surface))
        host.sizingOptions = []
        host.setFrameSize(window.contentLayoutRect.size)
        window.contentView = host
        window.orderFront(nil)
        try await settle(window)
        // Sizes describe the whole main window, including its native unified toolbar.
        if titled { window.setFrame(CGRect(origin: OffscreenTestWindow.origin, size: size), display: true) }
        else { window.setContentSize(size) }
        try await settle(window)
        for web in descendants(host).compactMap({ $0 as? WKWebView }) where !web.isHiddenOrHasHiddenAncestor {
            if web === liveWebView { continue }
            XCTAssertFalse(web.configuration.websiteDataStore.isPersistent)
            guard checkedWebViews.insert(ObjectIdentifier(web)).inserted else { continue }
            let deadline = Date().addingTimeInterval(10)
            while (web.isLoading || web.title != "UI snapshot") && Date() < deadline { try await SafeSleep.sleep(.milliseconds(50)) }
            // Keep native surfaces reviewable when the host cannot start WebKit. Any visible
            // missing pane fails its capture and is listed in INDEX; never emit a blank substitute.
            if web.title == "UI snapshot" {
                if web.url?.absoluteString != "about:blank" {
                    XCTAssertTrue(web.url?.isFileURL == true)
                    XCTAssertEqual(web.url?.deletingLastPathComponent().resolvingSymlinksInPath(), UISnapshotMode.isolatedHome.resolvingSymlinksInPath())
                }
                let title = try await web.evaluateJavaScript("String(document.querySelector('h1') ? document.querySelector('h1').textContent : '')") as? String
                XCTAssertTrue(["claude.ai content", "Slack content", "Artifact preview"].contains(title ?? ""), "Only local neutral HTML may be loaded")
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
        var renderedSegments = ""
        while true {
            let maxOffset = max(0, document.bounds.height - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: document.isFlipped ? offset : maxOffset - offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(window)
            renderedSegments += " " + Self.visibleText(in: window)
            try await capture(window, surface: surface + String(format: "-%02d", segment), size: size,
                fixture: fixture + "; scroll y=\(Int(offset)) of \(Int(maxOffset))")
            if offset >= maxOffset { break }
            offset = min(maxOffset, offset + scroll.contentView.bounds.height * 0.82)
            segment += 1
            XCTAssertLessThan(segment, 40, "Scroll content did not converge")
            if segment >= 40 { break }
        }
        if surface == "settings-window-voice-push-to-talk" {
            for text in ["voice chat", "hold to talk", "shortcut key", "shortcut modifiers", "auto-mute during meetings"] {
                XCTAssertTrue(renderedSegments.contains(text), "Missing Voice / Push-to-talk control: " + text)
            }
        }
        if surface == "settings-window-general" {
            for text in ["agent names and personas", "generate lines with your claude cli", "appearance", "colour theme",
                "claude code", "connected", "allows continuation prompts and spinning checks on your account.", "recovery details"] {
                XCTAssertTrue(renderedSegments.contains(text), "Missing General control across scroll segments: " + text)
            }
        }
    }

    private func scrollHorizontalToEnd(_ window: OffscreenTestWindow) async throws {
        // Surfaces without horizontal overflow (for example the answer inbox) have nothing to scroll.
        guard let scroll = descendants(window.contentView!).compactMap({ $0 as? NSScrollView })
            .first(where: { ($0.documentView?.bounds.width ?? 0) > $0.contentView.bounds.width + 100 }) else { return }
        let end = max(0, (scroll.documentView?.bounds.width ?? 0) - scroll.contentView.bounds.width)
        scroll.contentView.scroll(to: CGPoint(x: end, y: scroll.contentView.bounds.minY))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(window)
    }

    private func capture(_ window: OffscreenTestWindow, surface: String, size: CGSize, fixture: String) async throws {
        progress("capture \(surface) \(appearance) \(Int(size.width))")
        defer { if !surface.hasSuffix("-live") { try? writeIndex() } }
        var content = Self.visibleText(in: window)
        if surface.hasPrefix("missions") || surface == "recovery-failed",
           let workspace = descendants(window.contentView!).compactMap({ $0 as? ModuleWorkspaceView }).first,
           let module = workspace.modules[.missions] {
            content = Self.visibleText(in: window, roots: [module])
            // Daemon health is window-level chrome outside the Missions module.
            if surface == "missions-daemon-down" {
                let chrome = Self.visibleText(in: window)
                XCTAssertTrue(chrome.contains("daemon down") && chrome.contains("retry"), chrome)
            }
        }
        func contentMatches() -> Bool {
            do { try Self.validateExpectedContent(content, surface: surface); return true }
            catch {
                progress("content assertion failed for \(surface): \(content)")
                let reason = error.localizedDescription
                rejected["\(surface)-\(appearance)-\(Int(size.width)).png"] = reason
                XCTFail("Expected content missing from \(surface): \(reason)")
                // AppKit internally throws/catches Gestures.InvalidTransition while
                // retiring frame recognizers. Rethrowing our content error across
                // async XCTest teardown lets its last-error observer report that
                // unrelated error instead. The assertion above still fails; omit the
                // rejected image and continue, just as for unavailable web.
                return false
            }
        }
        let webSurface = surface.hasPrefix("web-") || surface.hasPrefix("settings-web-")
        if !webSurface && !contentMatches() { return }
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
            if web === liveWebView {
                if let livePageImage {
                    let sx = size.width / view.bounds.width, sy = size.height / view.bounds.height
                    let y = view.isFlipped ? view.bounds.height - rect.maxY : rect.minY
                    pages.append((livePageImage, CGRect(x: rect.minX * sx, y: y * sy, width: rect.width * sx, height: rect.height * sy)))
                }
                // If WebKit is blocked, preserve the actual native pane and report it.
                // Never manufacture an artifact/sign-in/error document as a substitute.
                continue
            }
            guard web.title == "UI snapshot" else {
                let name = "\(surface)-\(appearance)-\(Int(size.width)).png"
                omitted.append(name)
                XCTFail("Local WebKit page unavailable for \(name); host must allow WebKit helper services. No substitute PNG written.")
                return
            }
            let domText = try await web.evaluateJavaScript("document.body.innerText") as? String ?? ""
            content += " " + domText.lowercased()
            let webImage = try await web.takeSnapshot(configuration: nil)
            let sx = size.width / view.bounds.width, sy = size.height / view.bounds.height
            let y = view.isFlipped ? view.bounds.height - rect.maxY : rect.minY
            pages.append((webImage, CGRect(x: rect.minX * sx, y: y * sy, width: rect.width * sx, height: rect.height * sy)))
        }
        if webSurface && !contentMatches() { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.windowBackgroundColor.setFill()
        NSRect(origin: .zero, size: size).fill()
        NSImage(cgImage: image, size: size).draw(in: NSRect(origin: .zero, size: size))
        // WebKit is remotely composited; preserve its actual position inside the native chrome.
        for (page, rect) in pages { page.draw(in: rect) }
        NSGraphicsContext.restoreGraphicsState()
        try assertNonBlank(bitmap, label: surface)
        let data = surface.hasPrefix("layout-") ? try XCTUnwrap(bitmap.representation(using: .png, properties: [:])) : try cappedPNG(bitmap, keepSize: surface == "hotfix-map" || Int(size.width) == 1280 || surface.hasPrefix("map-theme-") || surface.hasPrefix("modules-preset-") || surface.hasPrefix("system-health"))
        let name = surface.hasPrefix("layout-") ? "\(surface)-\(Int(size.width))-\(appearance).png" : "\(surface)-\(appearance)-\(Int(size.width)).png"
        try data.write(to: destination.appendingPathComponent(name), options: .atomic)
        let decoded = try XCTUnwrap(NSBitmapImageRep(data: data))
        try assertNonBlank(decoded, label: name)
        if Int(size.width) == 1280 { XCTAssertEqual(decoded.pixelsWide, 1280); XCTAssertEqual(decoded.pixelsHigh, Int(size.height)) }
        entries.append(Entry(name: name, surface: surface, window: size,
            pixels: CGSize(width: decoded.pixelsWide, height: decoded.pixelsHigh), appearance: appearance, fixture: fixture, bytes: data.count))
    }

    private static func pressAccessibilityButton(_ label: String, in root: NSView) -> Bool {
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        func press(_ object: AnyObject, depth: Int = 0) -> Bool {
            guard depth < 40 else { return false }
            if object.accessibilityLabel?() == label, object.accessibilityPerformPress?() == true { return true }
            return (object.accessibilityChildren?() ?? []).contains { press($0 as AnyObject, depth: depth + 1) }
        }
        return press(root)
    }

    /// Query the shipping accessibility tree, excluding hidden tabs and off-viewport rows.
    /// This works in the restricted runner without Vision's external model services.
    static func visibleText(in window: OffscreenTestWindow, roots suppliedRoots: [AnyObject]? = nil) -> String {
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApplication.shared.accessibilityAttributeValue(enhanced)
        NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApplication.shared.accessibilitySetValue(previous, forAttribute: enhanced) }
        func labels(_ object: AnyObject, depth: Int = 0) -> [String] {
            guard depth < 40 else { return [] }
            if let frame = object.accessibilityFrame?(), frame != .zero, !frame.intersects(window.frame) { return [] }
            var result: [String] = []
            if let label = object.accessibilityLabel?() { result.append(label) }
            if let value = object as? NSObject, value.responds(to: NSSelectorFromString("accessibilityValue")),
               let text = value.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String { result.append(text) }
            // A native list builds its accessibility rows only for a real client, so walk its row views.
            let children = object is NSTableView || object is NSTableRowView || object is NSTableCellView
                ? (object as! NSView).subviews : object.accessibilityChildren?() ?? []
            for child in children { result += labels(child as AnyObject, depth: depth + 1) }
            return result
        }
        // Native Settings tabs and unified toolbar controls are siblings of contentView.
        let roots: [AnyObject] = suppliedRoots ?? ([window.contentView!] + (window.toolbar?.items.compactMap { $0.view } ?? []))
        return roots.flatMap { labels($0) }.joined(separator: " ").lowercased().replacingOccurrences(of: "’", with: "'")
    }

    static func validateExpectedContent(_ text: String, surface: String) throws {
        var expected: [String] = []
        if surface.hasSuffix("-live") { expected = ["orchestrator"] }
        else if surface == "modules-native-expanded-map" { expected = ["live map", "last successful update", "session", "agent"] }
        else if surface == "modules-hidden-orchestrator" { expected = ["hidden modules", "restore orchestrator"] }
        else if surface == "cast-decisions-end" { expected = ["missions", "needs you", ModuleID.cast.title.lowercased(), "live map"] }
        else if surface.hasPrefix("modules-") {
            let store = ModuleLayoutStore.shared
            let visible = store.expanded.map { [$0] } ?? store.layout.columns.flatMap { $0 }.filter { !store.layout.hidden.contains($0) }
            expected = visible.map { $0.title.lowercased() }
        }
        else if surface.hasPrefix("settings-window-") {
            let section = surface.replacingOccurrences(of: "settings-window-", with: "").components(separatedBy: "-").first ?? ""
            expected = ["settings", "general", "accounts", "voice", "models", "advanced"]
            if surface.hasSuffix("-01") {
                switch section {
                case "general":
                    expected += ["agents", "agent names and personas", "appearance", "colour theme", "claude code", "connected"]
                    for forbidden in ["install claude code", "get claude desktop", "off by default. when enabled"] where text.contains(forbidden) {
                        throw ContentError(message: "Connected General must keep installation help and recovery details demoted: " + forbidden)
                    }
                case "accounts": expected += ["orchestrator home", "add account", "check accounts"]
                case "voice": expected += ["voice health"]
                case "models": expected += ["model routing", "watch for new models", "claude code", "codex"]
                case "panels": expected += ["workspace", "reset layout"]
                case "setup": expected += ["welcome to orbit", "connect claude code"]
                case "advanced": expected += ["use the cli chat instead of claude.ai"]
                default: throw ContentError(message: "Unknown Settings section " + section)
                }
            }
        }
        else if surface == "cli-chat-artifact-permission" {
            expected = ["orchestrator", "sample overview", "expand sample overview", "phone access unavailable"]
        }
        else if surface.hasPrefix("chat-artifact-card") { expected = ["sample overview", "expand sample overview"] }
        else if surface == "chat-artifact-expanded" { expected = ["sample overview", "close"] }
        else if surface.hasPrefix("meeting-muted") {
            expected = ["muted · in a meeting"]
            if surface == "meeting-muted-cast" { expected += [ModuleID.cast.title.lowercased(), "orchestrator", "ready in text"] }
        }
        else if surface == "permission-expired" {
            expected = ["permission expired"]
            for forbidden in ["waiting on you", "allow once", "always allow", "deny"] where text.contains(forbidden) {
                throw ContentError(message: "Expired permission still offers an active decision: " + forbidden)
            }
        }
        else if surface == "recovery-failed" { expected = ["needs you · 0", "nothing needs you"] }
        else if surface.hasPrefix("command-centre") { expected = ["last successful update", "session", "agent", "orchestrator"]
            if surface.contains("stale") || surface.contains("failed") { expected += ["stale", "retry", "last seen 14m ago"] } }
        else if surface == "mission-detail" { expected = ["full answer panel", "which sample palette", "ocean", "forest"] }
        else if surface.hasPrefix("missions") {
            expected = ["needs you"]
            if surface == "missions" { expected += ["updated", "which sample palette", "working"] }
            if ["missions-recovery", "missions-model-watch-apply", "missions-permission-waiting"].contains(surface) {
                expected += ["needs you · 0", "nothing needs you"]
                for forbidden in ["needs you · session recovery", "let it continue", "stop it", "evidence and unified diff", "allow once", "exact scope:"] where text.contains(forbidden) {
                    throw ContentError(message: "An automatic signal leaked into Needs you: " + forbidden)
                }
            }
            if surface == "missions-question-full" { expected += ["before proceeding", "free docking labels", "all labels visible", "send answer", "ocean", "forest"] }
            if surface == "missions-empty" { expected += ["nothing needs you"] }
            if surface == "missions-sent" { expected += ["nothing needs you", "done today · 0"] }
            if surface == "missions-delivered" { expected += ["nothing needs you", "done today · 0"] }
            if surface == "missions-refused-stale" { expected += ["refused · the ask changed, review the new version", "needs you · 1", "review", "post the revised sample update", "done today · 0", "please review the updated spacing"] }
            if surface == "missions-stale-data" { expected += ["stale data", "last updated", "which sample palette"] }
            if surface.hasPrefix("missions-disconnected") { expected += ["disconnected", "check again"] }
            if surface == "missions-disconnected" { expected += ["which sample palette", "reconnect claude code to answer"] }
            if surface == "missions-disconnected-empty" {
                expected += ["unavailable", "can't check what needs you while claude code is disconnected"]
                for forbidden in ["nothing needs you", "remain available", "last updated", "connect claude code to see", "install claude code", "running ·", "live now", "running work"] where text.contains(forbidden) {
                    throw ContentError(message: "Misleading empty disconnected inbox: " + forbidden)
                }
            }
            if surface == "missions-daemon-down" { expected += ["which sample palette"] }
        }
        else if surface.hasPrefix("orchestrator") {
            expected = ["orchestrator", "send"]
            if surface.contains("permission") { expected += ["permission", "allow once", "deny"] }
            else { expected += [surface.contains("empty") ? "what can i help with" : "review the sample plan"] }
            if surface == "orchestrator-failed" { expected += ["check your connection"] }
            if surface == "orchestrator-interrupted" { expected += ["interrupted", "resume"] }
        }
        else if surface == "menubar-badge-recovery" { expected = [] }
        else if ["menubar-badge-model-watch", "menubar-badge-permission"].contains(surface) { expected = [] }
        else if surface == "menubar-badge-count" { expected = ["8"] }
        else if surface == "menubar-badge-unavailable" { expected = ["unavailable"] }
        else if surface.hasPrefix("menubar-answer-") {
            expected = ["needs you", "team", "settings", "requests"]
            if surface.hasSuffix("-01") {
                if surface.contains("refused") { expected += ["refused · the ask changed, review the new version", "review", "revised cards", "needs you · 8"] }
                else { expected += ["needs you · 7"] }
            }
        }
        else if surface.hasPrefix("menubar-review-") {
            expected = ["needs you", "team", "settings", "requests"]
            if surface.hasSuffix("-01") {
                expected += ["waiting on you", "review"]
                if surface.contains("sample-ask-8-") { expected += ["all labels visible", "ocean", "forest"] }
            }
        }
        else if surface.hasPrefix("menubar-needs-you") {
            expected = ["needs you", "team", "settings", "requests"]
            if surface.hasSuffix("-01") { expected += ["which sample palette", "waiting on you", "review", "can't speak", "voice model not installed", "connected"] }
        }
        else if surface.hasPrefix("menubar-team") {
            expected = ["needs you", "team", "settings"]
            guard ["meet the team", "meridian", "vector", "sentinel", "voyager", "nova", "atlas", "nebula", "iris", "echo"].contains(where: { text.contains($0) }) else {
                throw ContentError(message: "Roster content missing in \(surface): \(text)")
            }
        }
        else if surface.hasPrefix("menubar-settings") {
            expected = ["needs you", "team", "settings"]
            guard ["crashes", "claude code", "voice health", "voice register", "neural voice", "voice updates", "voice for", "integrations", "persona", "history log", "check for updates", "pronunciation", "codex", "claude integration", "speaking style"].contains(where: { text.contains($0) }) else {
                throw ContentError(message: "Settings content missing in \(surface): \(text)")
            }
        }
        else if surface.hasPrefix("system-health") { expected = ["system health", "orbit", "footprint", "the mac", "memory pressure", "agent processes"] }
        else if surface == "onboarding-opened-live-work" { expected = ["missions", "orchestrator", "live map", "which sample palette"] }
        else if surface.hasPrefix("onboarding-") { expected = ["set up orbit", "step"] }
        else if surface.hasPrefix("agent-bar") { expected = ["agents"] }
        else if surface == "about" { expected = ["orbit"] }
        else if surface.contains("web-") { expected = [surface.contains("claude") ? "claude.ai content" : "slack content", "offline fixture · web content not loaded"] }
        else if surface.hasPrefix("settings-") {
            let headings = ["set up orbit", "claude code", "panels", "workspace", "orbit", "install", "notifications", "microphone", "slack"]
            guard headings.contains(where: { text.contains($0) }) else {
                throw ContentError(message: "Missing settings content in \(surface): \(text)")
            }
        }
        guard !text.isEmpty, expected.allSatisfy({ text.contains($0) }) else {
            throw ContentError(message: "Wrong screen for \(surface). Expected \(expected); rendered: \(text)")
        }
        if surface.hasPrefix("command-centre") {
            guard text.range(of: #"\d+ sessions?.*\d+ agents?"#, options: .regularExpression) != nil else {
                throw ContentError(message: "Map summary missing in \(surface): \(text)")
            }
        }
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
        // Earlier lane-specific tests wrote unindexed PNGs in sibling directories.
        // Remove only their fixed, harness-owned filenames during consolidation.
        let root = destination.deletingLastPathComponent()
        let legacy: [(String, [String], Int)] = [
            ("native-modules", ["modules-native-default", "modules-native-cast", "modules-native-expanded-map"], 1280),
            ("native-modules", ["settings-native-general"], 620),
            ("system-health", ["system-health"], 1280),
            ("system-health", ["system-health-narrow"], 360)
        ]
        for (folder, surfaces, width) in legacy {
            for surface in surfaces {
                for appearance in ["light", "dark"] {
                    let url = root.appendingPathComponent(folder).appendingPathComponent("\(surface)-\(appearance)-\(width).png")
                    if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                }
            }
        }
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

        Captured \(entries.count) PNGs; \(omitted.count) unavailable web captures.
        Generated by `UISnapshotHarness.testAllSurfaces` from the shipping app types.
        `scripts/ui-snapshots.sh` builds and runs these captures in release configuration.
        All windows are transparent `OffscreenTestWindow`s at (-40000, -40000).
        Fixtures only: disclosed native offline web placeholders, isolated preferences/storage, fake CLI probe,
        invented asks/sessions and six timed transcript lines. No daemon connection, real sessions,
        speech history, account photo, cookies, chat or Slack content is read.
        Main-window sizes include the native unified toolbar. PNGs are at most 300,000 bytes;
        1280×800 captures stay exactly 1 pixel per point. RGB precision may be reduced to meet the cap.
        Settings and menu content scroll with 18% overlap, including the bottom segment.
        This branch has nine onboarding steps (1–9), including Connect Claude Code and the required voice download.
        Both connection states are captured with a fake CLI runner.
        Wave B: Default, Comms and Map focus at both main-window sizes; native collapse/expand;
        Settings General, Accounts, Voice/Push-to-talk, Models/Providers, Panels, Setup and Advanced;
        CLI inline artifact with linked permission summary; System Health at 1280 and 360; Spinning + Stuck;
        model-watch Apply proposal; expired permission after a verified denial; failed recovery after three injected resumes;
        meeting-muted Cast stage and menu-bar status; named Restore controls for hidden columns. Every surface is captured in light and dark.
        Missions content assertions read only its module, including all retained Wave A inbox states.
        Inventory also includes mission inspector, settings sheet (installation options expanded),
        onboarding, menu-bar Team and Settings, About, both web panes, native sign-in popup chrome,
        and Settings web-panel sheets. Web panes show labelled native offline fixtures; no WebKit page load is claimed. No external
        authentication or system permission dialog is opened.

        | PNG | Surface | Window (pt) | PNG (px) | Appearance | Fixture | Bytes |
        | --- | --- | --- | --- | --- | --- | ---: |
        """
        if !completedMatrix || !omitted.isEmpty || !rejected.isEmpty {
            text = text.replacingOccurrences(of: "# Pulsar UI snapshots\n", with:
                "# Pulsar UI snapshots\n\n**Incomplete run: \(entries.count) PNGs; \(omitted.count) unavailable web captures; \(rejected.count) rejected content captures. XCTest did not pass.**\n")
        }
        for e in entries.sorted(by: { $0.name < $1.name }) {
            text += "\n| [\(e.name)](\(e.name)) | \(e.surface) | \(Int(e.window.width))×\(Int(e.window.height)) | \(Int(e.pixels.width))×\(Int(e.pixels.height)) | \(e.appearance) | \(e.fixture) | \(e.bytes) |"
        }
        text += "\n"
        if !omitted.isEmpty {
            text += "\n## Incomplete run: WebKit unavailable\n\nThe host prevented local WebKit pages from loading. The XCTest failed. These captures were omitted; no blank or mock replacements were written:\n\n"
            text += omitted.sorted().map { "- `\($0)`" }.joined(separator: "\n") + "\n"
        }
        if !rejected.isEmpty {
            text += "\n## Rejected content captures\n\n"
            text += rejected.keys.sorted().map { "- `\($0)`: \(rejected[$0]!)" }.joined(separator: "\n") + "\n"
        }
        try text.write(to: destination.appendingPathComponent("INDEX.md"), atomically: true, encoding: .utf8)
    }

    private func progress(_ message: String) { FileHandle.standardError.write(Data("UI_SNAPSHOT_PROGRESS \(message)\n".utf8)) }

    private func dispose(_ window: OffscreenTestWindow) {
        window.orderOut(nil); window.contentView = nil; window.close()
        mountedWindows.removeAll { $0 === window }
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func slug(_ value: String) -> String { value.lowercased().replacingOccurrences(of: " ", with: "-").replacingOccurrences(of: ".", with: "-") }
    private struct ContentError: LocalizedError { let message: String; var errorDescription: String? { message } }
    private enum SnapshotError: Error { case oversize, blank, wrongScreen }
}

@MainActor
final class UISnapshotHarnessValidationTests: XCTestCase {
    func testRenderedTextGateReadsNativeOffscreenContent() async throws {
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 680, height: 300),
            styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.contentView = nil; window.close() }
        let host = NSHostingView(rootView: VStack {
            Text("Missions · Which sample palette? Ocean Forest").font(.title)
            Text("Hidden wrong destination").accessibilityHidden(true)
        }.frame(width: 680, height: 300).background(Color.white).foregroundStyle(.black))
        window.contentView = host; window.orderFront(nil)
        try await SafeSleep.sleep(.milliseconds(120))
        host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
        let text = UISnapshotHarness.visibleText(in: window)
        XCTAssertTrue(text.contains("missions"), text)
        XCTAssertFalse(text.contains("hidden wrong destination"), text)
        XCTAssertFalse(window.isOnAnyScreen)
    }

    func testWaveBContentGatesRejectChromeWithoutRequiredSurfaceContent() throws {
        let chrome = "missions orchestrator live map slack settings voice general accounts models advanced"
        for surface in ["modules-default", "modules-comms", "modules-map-focus",
            "settings-window-general-01", "settings-window-accounts-01", "settings-window-voice-push-to-talk-01",
            "settings-window-models-providers-01", "settings-window-advanced-01", "cli-chat-artifact-permission",
            "system-health", "system-health-narrow", "missions-recovery", "missions-model-watch-apply",
            "modules-native-cast", "modules-preset-default", "permission-expired", "recovery-failed",
            "missions-permission-waiting", "meeting-muted-cast", "meeting-muted-menubar"] {
            XCTAssertThrowsError(try UISnapshotHarness.validateExpectedContent(chrome, surface: surface), surface)
        }
        let unavailable = "missions unavailable can't check what needs you while claude code is disconnected check again"
        XCTAssertNoThrow(try UISnapshotHarness.validateExpectedContent(unavailable, surface: "missions-disconnected-empty"))
        for misleading in ["nothing needs you", "last updated", "connect claude code to see your live agents", "running · 5"] {
            XCTAssertThrowsError(try UISnapshotHarness.validateExpectedContent(unavailable + " " + misleading,
                surface: "missions-disconnected-empty"))
        }
    }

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


/// System control specimen for sidebar metrics; explicitly not a Finder screenshot.
private struct NativeSidebarSpecimen: View {
    var body: some View {
        List {
            Section("Favourites") {
                Label("Recents", systemImage: "clock")
                Label("Applications", systemImage: "square.stack.3d.up")
                Label("Desktop", systemImage: "desktopcomputer")
                Label("Documents", systemImage: "doc")
                Label("Downloads", systemImage: "arrow.down.circle")
            }
            Section("Locations") { Label("This Mac", systemImage: "laptopcomputer") }
        }.listStyle(.sidebar).font(.system(size: 13)).background(SidebarMaterial())
    }
}
