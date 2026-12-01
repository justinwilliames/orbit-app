import AppKit

/// LaunchServices sends an open-app Apple event for Finder, Dock and Spotlight.
/// A direct launchd job has no such event. The installed job also sets an explicit flag.
struct LaunchPresentation {
    let cleanExit: Bool
    let firstLaunch: Bool
    let launchedByService: Bool
    let headless: Bool

    var isUserAction: Bool { !headless && !launchedByService && (cleanExit || firstLaunch) }

    @MainActor
    func present(using presenter: WindowPresenting) {
        if isUserAction { presenter.show(activate: true) }
        else { presenter.preload() }
    }
}

@MainActor
protocol WindowPresenting: AnyObject {
    func preload()
    func show(activate: Bool)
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
