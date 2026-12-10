import Combine
import AppKit
import MLX
import Sparkle
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var httpServer: PulsarHTTPServer?
    private var terminationSignal: DispatchSourceSignal?
    private var aboutWindow: NSWindow?
    private var speakingCard: SpeakingCardController?
    /// Live map of the user's Claude sessions — polled for the whole app
    /// lifetime so the menu-bar count and spoken updates work with the window closed.
    let agentStore = AgentMapStore()
    fileprivate lazy var commandCentre = CommandCentreWindowController(store: agentStore, viewModel: viewModel)
    /// Direct handle for SwiftUI views: under @NSApplicationDelegateAdaptor,
    /// `NSApp.delegate` is SwiftUI's proxy, so casting it to AppDelegate fails.
    private(set) static weak var shared: AppDelegate?
    /// Posted (distributed) by scripts or a Claude mod to open the Command Centre.
    static let openCommandCentreNotification = Notification.Name("team.yourorbit.Pulsar.openCommandCentre")
    let viewModel = DashboardViewModel()

    // Private GitHub releases cannot serve Sparkle's unauthenticated feed.
    // Keep Sparkle available for public distributions, but do not start its
    // background checker in the current private build. Settings provides an
    // authenticated GitHub Releases link instead.
    let updaterController = SPUStandardUpdaterController(
        startingUpdater: !AppDelegate.isPrivateDistribution,
        updaterDelegate: UpdateEvents.shared,
        userDriverDelegate: nil
    )

    static var isPrivateDistribution: Bool {
        PulsarAppInfo.object(forInfoDictionaryKey: "PulsarPrivateDistribution") as? Bool ?? false
    }

    /// Fires BEFORE the SwiftUI scenes (the MenuBarExtra status item) are
    /// created, so this is the right place to bail on a duplicate launch — the
    /// doomed process exits before it can install a second menu-bar glyph or
    /// clash on the HTTP port. See SingleInstanceGuard.
    func applicationWillFinishLaunching(_ notification: Notification) {
        _ = LaunchHealth.began
        // The View menu carries its own Enter Full Screen item (ModuleMenu); stop AppKit adding a second.
        UserDefaults.standard.register(defaults: [FullScreenChrome.appKitMenuItemKey: false])
        guard SingleInstanceGuard.acquire() else {
            NSLog("[Pulsar] duplicate launch — deferring to the instance that already holds the lock; exiting so only one menu item + one server remain")
            // exit(0), not NSApp.terminate: terminate runs the full AppKit
            // teardown cycle (and can still momentarily realise the status
            // item); exit(0) is immediate and clean. It's a *successful* exit,
            // so launchd's KeepAlive{SuccessfulExit=false} won't relaunch it.
            exit(0)
        }
        ExceptionCapture.shared.install()
        NativeEventActions.install()
        SettingsEvents.shared.start()
        DiagnosticVitals.shared.start()
        LocalEvents.shared.record("launch.start", surface: "app")
        MainThreadWatchdog.shared.start()
        // Settings > Appearance (System, Light or Dark). The dev-only PULSAR_APPEARANCE
        // screenshot override wins when set. Not DEBUG-gated: screenshots are taken of release builds.
        AppearanceStore.apply(AppearanceStore.shared.launchMode())
        // Dev-only live switch for testing (posted by a developer, unused otherwise).
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(debugAppearanceChanged(_:)),
            name: Notification.Name("team.yourorbit.Pulsar.debugAppearance"), object: nil,
            suspensionBehavior: .deliverImmediately
        )
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            // The fallback must run even if AppKit's main queue stalls in teardown.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 3) {
                exit(0)
            }
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        }
        terminationSignal = source
        source.resume()
    }

    @objc nonisolated private func debugAppearanceChanged(_ notification: Notification) {
        guard let value = notification.object as? String,
              let override = AppearanceOverride(rawValue: value) else { return }
        Task { @MainActor in NSApp.appearance = override.appearance }
    }

    private var dockBadge: AnyCancellable?
    func applicationDidFinishLaunching(_ notification: Notification) {
        BundledFonts.register()
        AppLedger.start()
        _ = OrchestratorSender.shared // Migrate stale composer journal presentation on launch.
        AppDelegate.shared = self
        if !UISnapshotMode.enabled { SetupRecord.restore(defaults: .standard, home: FileManager.default.homeDirectoryForCurrentUser) }
        // Reinstall the shipped skills once per app build; changed files are backed up first.
        if !UISnapshotMode.enabled { try? ClaudeIntegrationInstaller().refreshSkillsAfterUpdate() }
        WorkLogStore.shared.start()
        SeatRotationService.shared.start() // Daily Orchestrator seat rotation, checked on wake.
        dockBadge = UserWaits.badge(workLog: .shared, sessions: .shared)
            .sink { NSApp.dockTile.badgeLabel = $0 }
        ClaudeConnection.shared.start()
        SessionLauncherService.shared.start()
        ModelWatchService.shared.start()
        AnswerInbox.shared.start()
        StallRecoveryService.shared.start()
        agentStore.start()
        commandCentre.preload()
        DistributedNotificationCenter.default().addObserver(
            forName: AppDelegate.openCommandCentreNotification, object: nil, queue: .main
        ) { note in
            // Options ride in `object` (a string), which distributed notifications
            // always deliver: "nofocus" brings the window up without taking keyboard
            // focus from the user's current app. ("noarrange" is accepted and ignored.)
            let opts = (note.object as? String ?? "").split(separator: ",").map(String.init)
            MainActor.assumeIsolated {
                AppDelegate.shared?.commandCentre.show(activate: !opts.contains("nofocus"))
                if opts.contains("needs") || opts.contains("needs-you") || opts.contains("waiting") {
                    NotificationCenter.default.post(name: CommandCentreView.showWaiting, object: nil)
                }
            }
        }
        LiveSessionStore.shared.start()

        viewModel.onDronesChanged = { [weak self] in self?.agentStore.refresh() }
        viewModel.connect()
        // A floating card shows who is speaking while Orbit is in the background.
        speakingCard = SpeakingCardController(playback: viewModel.playback, lipSync: viewModel.lipSync,
                                              portraitManager: viewModel.portraitManager,
                                              stopSpeech: { [weak viewModel] in Task { await viewModel?.skip() } })
        speakingCard?.start()

        // Start the in-process HTTP server. Phase 5 is complete: the Swift
        // app is now the sole listener on port 7865.
        //
        // `startup()` restores persisted in-flight state BEFORE arming the
        // listener, so a `/subagent/stop` can't arrive-and-no-op ahead of the
        // restore (which would then resurrect the just-stopped drone). Ordering
        // is inside the actor-safe `startup()`, so it can't race here.
        httpServer = PulsarHTTPServer()
        if let httpServer {
            VoiceChatService.shared.start(queue: httpServer.audioQueue, broadcaster: httpServer.sseBroadcaster)
            DictationService.shared.start()
            Task {
                await httpServer.startup()
            }
        }

        NSLog("[Pulsar] AppDelegate finished launching, HTTP server on \(PulsarHTTPServer.migrationPort)")

        let defaults = UserDefaults.standard
        let cleanExit = FileManager.default.fileExists(atPath: Self.cleanExitMarker.path)
        let firstLaunch = !defaults.bool(forKey: "application.hasLaunched")
        let env = ProcessInfo.processInfo.environment
        let service = env["XPC_SERVICE_NAME"] ?? env["LAUNCH_JOBKEY_LABEL"] ?? ""
        let directLaunchd = getppid() == 1 && !service.hasPrefix("application.") && NSAppleEventManager.shared().currentAppleEvent == nil
        let launch = LaunchPresentation(cleanExit: cleanExit, firstLaunch: firstLaunch,
            launchedByService: env["PULSAR_LAUNCH_AGENT"] == "1" || service == "team.yourorbit.Pulsar" || directLaunchd,
            headless: env["PULSAR_HEADLESS_RELAUNCH"] == "1", wasOpen: CommandCentreWindowState().wasOpen)
        defaults.set(true, forKey: "application.hasLaunched")
        try? FileManager.default.removeItem(at: Self.cleanExitMarker)
        launch.present(using: commandCentre)
        CrashCaptureStore.shared.start()
        MainThreadWatchdog.shared.start()
    }

    /// Clicking the app (Dock, Finder, Spotlight) while it runs with no window open.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        commandCentre.show()
        return true
    }

    private static var cleanExitMarker: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Pulsar/clean-exit")
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        LocalEvents.shared.record("app.terminate", surface: "app")
        // Keep AppKit's event loop responsive while the worker drains the final
        // batch, including the Quit press. Never sync the writer on the main queue.
        DispatchQueue.global(qos: .utility).async {
            LocalEvents.shared.flush()
            DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        VoiceChatService.shared.stop()
        commandCentre.saveWindowState()
        // MLX's default handler traps on unscoped errors during teardown.
        // This callback runs under MLX's lock and must not re-enter MLX.
        MLX.setErrorHandler { _, _ in }
        try? FileManager.default.createDirectory(at: Self.cleanExitMarker.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: Self.cleanExitMarker.path, contents: nil)
        // Stop speech FIRST — synchronously — so a mid-line quit goes quiet
        // immediately and no afplay/say child outlives the app. The audio child
        // is an INDEPENDENT process; without this it keeps playing to completion
        // after we exit. `terminateAll` reaches it via the teardown-safe global
        // registry (no actor await, which might not finish before the process
        // exits). Then stop the HTTP server so no new line can enqueue.
        LiveAudioPlayers.shared.terminateAll()
        httpServer?.stop()
        // Let a line mid-synthesis finish before exit() runs MLX's static destructors,
        // which free the Metal libraries the synth thread is still using. If it cannot
        // finish in time, leave without running those destructors at all.
        if !KokoroVoiceClient.quiesceForTermination(timeout: 3) {
            NSLog("[Pulsar] Kokoro still synthesising at quit; exiting without C++ teardown")
            _exit(0)
        }
    }

    /// The Command Centre window is on screen. The speaking card hides only then.
    var commandCentreOnScreen: Bool { commandCentre.isOnScreen }

    /// Open the Command Centre window.
    func openCommandCentre(waiting: Bool = false) {
        NSLog("[Pulsar] opening Command Centre")
        commandCentre.show()
        if waiting { NotificationCenter.default.post(name: CommandCentreView.showWaiting, object: nil) }
    }

    func showAbout() {
        if let existing = aboutWindow, existing.isVisible {
            UserWindowPresentation.show(existing)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "About " + AppName.name
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: AboutView())
        window.center()
        UserWindowPresentation.show(window)
        aboutWindow = window
    }

}
