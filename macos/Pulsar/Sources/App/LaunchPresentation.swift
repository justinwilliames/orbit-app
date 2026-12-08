import AppKit

/// LaunchServices sends an open-app Apple event for Finder, Dock and Spotlight.
/// A direct launchd job has no such event. The installed job also sets an explicit flag.
struct LaunchPresentation {
    let cleanExit: Bool
    let firstLaunch: Bool
    let launchedByService: Bool
    let headless: Bool
    var wasOpen: Bool = false

    var isUserAction: Bool { !headless && !launchedByService && (cleanExit || firstLaunch) }

    @MainActor
    func present(using presenter: WindowPresenting) {
        if isUserAction { presenter.show(activate: true) }
        else {
            presenter.preload()
            if wasOpen { presenter.restoreInBackground() }
        }
    }
}

@MainActor
protocol WindowPresenting: AnyObject {
    func preload()
    func show(activate: Bool)
    func restoreInBackground()
}

extension WindowPresenting {
    func restoreInBackground() { preload() }
}

/// Written on every visibility/frame change so SIGKILL and crash relaunches retain intent.
struct CommandCentreWindowState {
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    var wasOpen: Bool { defaults.bool(forKey: "commandCentre.wasOpen") }
    var frame: NSRect? {
        guard let value = defaults.string(forKey: "commandCentre.savedFrame") else { return nil }
        let rect = NSRectFromString(value)
        return rect.width > 0 && rect.height > 0 ? rect : nil
    }
    func save(open: Bool, frame: NSRect) {
        defaults.set(open, forKey: "commandCentre.wasOpen")
        defaults.set(NSStringFromRect(frame), forKey: "commandCentre.savedFrame")
        defaults.synchronize()
    }
}

/// All AppKit fronting operations live here and require a user-action caller.
@MainActor
enum UserWindowPresentation {
    static func show(_ window: NSWindow, activate: Bool = true) {
        window.orderFrontRegardless()
        guard activate else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}
