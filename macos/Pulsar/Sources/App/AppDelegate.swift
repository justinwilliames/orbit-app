import AppKit
import MLX
import Sparkle
import SwiftUI

enum AppearanceOverride: String {
    case light, dark, system

    var appearance: NSAppearance? {
        switch self {
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        case .system: return nil
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var floatingPanel: FloatingPanelController?
    private var httpServer: PulsarHTTPServer?
    private var terminationSignal: DispatchSourceSignal?
    private var aboutWindow: NSWindow?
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
        updaterDelegate: nil,
        userDriverDelegate: nil
    )

    static var isPrivateDistribution: Bool {
        Bundle.main.object(forInfoDictionaryKey: "PulsarPrivateDistribution") as? Bool ?? false
    }

    // Tail after audio finishes — the head holds ~5s so there's a beat to read
    // the caption, then fades out (a longer hover reads as the speaker
    // overstaying). The caption linger in FloatingHeadsView is set LONGER than
    // this + the 0.9s fade on purpose, so the subtitle stays visible through the
    // fade and dissolves with the head rather than snapping out first.
    private static let tailAfterIdle: TimeInterval = 5.0
    // Absolute ceiling on visibility, measured from when the panel was
    // first shown. Hard belt-and-braces against a dropped/missed idle SSE
    // event leaving the portrait stuck on screen forever. Generous enough to
    // cover a long line + the 10s read tail.
    private static let maxVisibleDuration: TimeInterval = 45.0
    private var hideWorkItem: DispatchWorkItem?
    /// True while the panel is mid fade-out, so a new line can abort it.
    private var isFadingOut = false
    private var maxVisibleWorkItem: DispatchWorkItem?

    /// Fires BEFORE the SwiftUI scenes (the MenuBarExtra status item) are
    /// created, so this is the right place to bail on a duplicate launch — the
    /// doomed process exits before it can install a second menu-bar glyph, draw
    /// the floating overlay, or clash on the HTTP port. See SingleInstanceGuard.
    func applicationWillFinishLaunching(_ notification: Notification) {
        guard SingleInstanceGuard.acquire() else {
            NSLog("[Pulsar] duplicate launch — deferring to the instance that already holds the lock; exiting so only one overlay + one server remain")
            // exit(0), not NSApp.terminate: terminate runs the full AppKit
            // teardown cycle (and can still momentarily realise the status
            // item); exit(0) is immediate and clean. It's a *successful* exit,
            // so launchd's KeepAlive{SuccessfulExit=false} won't relaunch it.
            exit(0)
        }
        // Dev-only screenshot override (unset in normal use); nil leaves appearance
        // under macOS control. Not DEBUG-gated: screenshots are taken of release builds.
        NSApp.appearance = (ProcessInfo.processInfo.environment["PULSAR_APPEARANCE"]
            .flatMap(AppearanceOverride.init(rawValue:)) ?? .system).appearance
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        BundledFonts.register()
        AppLedger.start()
        _ = OrchestratorSender.shared // Migrate stale composer journal presentation on launch.
        AppDelegate.shared = self
        agentStore.onChange = { snap in
            let n = snap.needs.count
            NSApp.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
        }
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
        floatingPanel = FloatingPanelController(viewModel: viewModel)

        commandCentre.onSurfaceChanged = { [weak self] in self?.updateSpeechSurface() }
        viewModel.onPlaybackChanged = { [weak self] isActive in
            self?.updateFloatingPanel(isActive: isActive)
        }

        viewModel.onDronesChanged = { [weak self] in self?.agentStore.refresh() }
        viewModel.connect()

        // Start the in-process HTTP server. Phase 5 is complete: the Swift
        // app is now the sole listener on port 7865.
        //
        // `startup()` restores persisted in-flight state BEFORE arming the
        // listener, so a `/subagent/stop` can't arrive-and-no-op ahead of the
        // restore (which would then resurrect the just-stopped drone). Ordering
        // is inside the actor-safe `startup()`, so it can't race here.
        httpServer = PulsarHTTPServer()
        if let httpServer {
            Task {
                await httpServer.startup()
            }
        }

        NSLog("[Pulsar] AppDelegate finished launching, floatingPanel=\(floatingPanel != nil), SSE connecting, httpServer on \(PulsarHTTPServer.migrationPort)")

        // Launching Pulsar opens the Command Centre, not just the menu-bar item. After a
        // crash (no clean-exit marker: the LaunchAgent restarted us) it opens without taking
        // focus, so it never jumps over what the user is doing.
        let cleanExit = FileManager.default.fileExists(atPath: Self.cleanExitMarker.path)
        try? FileManager.default.removeItem(at: Self.cleanExitMarker)
        commandCentre.show(activate: cleanExit)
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

    func applicationWillTerminate(_ notification: Notification) {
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
        LiveAudioProcesses.shared.terminateAll()
        httpServer?.stop()
    }

    /// Open the Command Centre window.
    func openCommandCentre(waiting: Bool = false) {
        NSLog("[Pulsar] opening Command Centre")
        commandCentre.show()
        if waiting { NotificationCenter.default.post(name: CommandCentreView.showWaiting, object: nil) }
    }

    func showAbout() {
        if let existing = aboutWindow, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "About Pulsar"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: AboutView())
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        aboutWindow = window
    }

    func applicationDidBecomeActive(_ notification: Notification) { updateSpeechSurface() }
    func applicationDidResignActive(_ notification: Notification) { updateSpeechSurface() }

    private func updateSpeechSurface() {
        let next = commandCentre.speechSurface
        let handoff = viewModel.speechSurface.handoff(to: next, isPlaying: viewModel.playback.isPlaying)
        // Ordering out is immediate: a focus handoff must never fade over the strip.
        if next == .strip { concealFloatingPanel() }
        viewModel.speechSurface = next
        if handoff == .floatingHead || (next == .floatingHead && viewModel.panelShouldBeVisible) {
            updateFloatingPanel(isActive: true)
        }
    }

    private func concealFloatingPanel() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        maxVisibleWorkItem?.cancel()
        maxVisibleWorkItem = nil
        isFadingOut = false
        floatingPanel?.orderOut(nil)
        floatingPanel?.alphaValue = 1
    }

    private func updateFloatingPanel(isActive: Bool) {
        guard let panel = floatingPanel else {
            NSLog("[Pulsar] updateFloatingPanel called but panel is nil")
            return
        }

        // The user's head toggle still wins; otherwise the strip owns lines while
        // Command Centre is frontmost.
        guard PulsarConfig.shared.floatingHeadEnabled else {
            if panel.isVisible { hidePanel(reason: "floating-head-disabled") }
            return
        }
        guard viewModel.speechSurface == .floatingHead else {
            concealFloatingPanel()
            return
        }

        NSLog("[Pulsar] updateFloatingPanel isActive=\(isActive) wasVisible=\(panel.isVisible)")
        if isActive {
            hideWorkItem?.cancel()
            hideWorkItem = nil
            if isFadingOut {
                // A new line arrived mid fade-out — abort it and restore him.
                isFadingOut = false
                panel.alphaValue = 1
            }
            if !panel.isVisible {
                panel.alphaValue = 1
                panel.positionOnScreen()
                // orderFrontRegardless bypasses macOS 26's stricter activation
                // rules for non-activating panels — orderFront alone can be
                // ignored when the app has LSUIElement=true and no key window.
                panel.orderFrontRegardless()
                NSLog("[Pulsar] Panel ordered front at \(panel.frame)")
                scheduleMaxVisible()
            }
        } else {
            scheduleHide()
        }
    }

    private func scheduleHide() {
        hideWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.hidePanel(reason: "tail-after-idle")
            }
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.tailAfterIdle, execute: item)
    }

    /// Hard ceiling — if anything goes wrong with SSE idle events, this
    /// kicks the panel off screen after maxVisibleDuration regardless.
    private func scheduleMaxVisible() {
        maxVisibleWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // The ceiling is a safety net for a STUCK panel (a dropped idle
                // event leaving the overlay up forever) — NOT a cap on legitimate
                // activity. If participants are genuinely still present (a running
                // sub-agent drone, or Pulsar mid-line), don't yank the panel; just
                // re-arm the ceiling. Yanking an active panel was the bug that left
                // voices playing into a dark screen: the panel hid, the view model
                // never learned, and with drones permanently present no show edge
                // could re-fire. Only hide when nothing should be visible anymore.
                if self.viewModel.panelShouldBeVisible {
                    self.scheduleMaxVisible()
                } else {
                    self.hidePanel(reason: "max-visible-ceiling")
                }
            }
        }
        maxVisibleWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxVisibleDuration, execute: item)
    }

    private func hidePanel(reason: String) {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        maxVisibleWorkItem?.cancel()
        maxVisibleWorkItem = nil
        guard let panel = floatingPanel, panel.isVisible else {
            floatingPanel?.orderOut(nil)
            viewModel.playback.currentVoice = nil
            viewModel.playback.currentText = nil
            viewModel.playback.currentAgentCategory = nil
            floatingPanel?.resetToBaseSize()
            viewModel.panelWasHidden()
            return
        }
        // Slow, gentle fade rather than a snap: animate the whole panel's alpha to
        // 0, then order it out, clear state, and reset alpha + footprint — unless a
        // new line revived him mid-fade (the isFadingOut guard). Tune `duration`.
        isFadingOut = true
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.9
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            guard let self, self.isFadingOut else { return }
            self.isFadingOut = false
            panel.orderOut(nil)
            panel.alphaValue = 1
            self.viewModel.playback.currentVoice = nil
            self.viewModel.playback.currentText = nil
            panel.resetToBaseSize()
            self.viewModel.panelWasHidden()
        }
        NSLog("[Pulsar] Panel hidden (\(reason))")
    }
}
