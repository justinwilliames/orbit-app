import AppKit
import ApplicationServices

/// Places the Claude desktop app's window beside the Command Centre.
///
/// There is no API to embed another app's window, so the "workspace" is two real
/// windows tiled over one screen: Pulsar's Command Centre on the left, the real
/// Claude desktop app (with every Claude feature, mods included) on the right.
/// Placement goes through the Accessibility API, which needs the user's one-time
/// grant in System Settings → Privacy & Security → Accessibility.
///
/// Two behaviours of Claude's window found while proving this out (Nov 2026):
///  - Moving a window that is as wide as the screen gets its position clamped,
///    so the order is size → position → size.
///  - Claude runs with `AXEnhancedUserInterface` on, which animates the move;
///    the frame only reads back correct after ~1s. So we apply, wait, read back,
///    and re-apply once if it hasn't landed.
enum WorkspaceArranger {
    static let claudeBundleID = "com.anthropic.claudefordesktop"

    enum Outcome: Equatable {
        case arranged
        case needsAccessibility
        case claudeNotRunning
        case noClaudeWindow
        case didNotStick(String)

        var message: String {
            switch self {
            case .arranged: return "Claude is beside the Command Centre."
            case .needsAccessibility:
                return "Allow Pulsar in System Settings → Privacy & Security → Accessibility so it can place Claude's window beside this one."
            case .claudeNotRunning: return "Opening Claude… try Arrange again once its window is up."
            case .noClaudeWindow: return "Claude is running but has no open window. Open one, then Arrange."
            case .didNotStick(let why): return "Claude's window didn't move: \(why)"
            }
        }
    }

    /// True when Pulsar may control other apps' windows. With `prompt`, macOS
    /// shows its own "Pulsar would like to control this computer" dialog the
    /// first time (it shows nothing if the user already decided).
    static func isTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static var claudeApp: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID).first
    }

    static func launchClaude() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: claudeBundleID) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Tile `window` (left, `split` of the width) and Claude (right, the rest)
    /// across the visible frame of the window's screen.
    @MainActor
    static func arrange(_ window: NSWindow, split: CGFloat = 0.38, prompt: Bool = true) async -> Outcome {
        guard isTrusted(prompt: prompt) else { return .needsAccessibility }
        guard let claude = claudeApp else {
            launchClaude()
            return .claudeNotRunning
        }
        guard let screen = window.screen ?? NSScreen.main else { return .didNotStick("no screen") }

        // Leave native full screen first: a full-screen window owns its own Space,
        // so Claude can't sit beside it.
        if window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
            try? await Task.sleep(for: .milliseconds(900))
        }

        let vis = screen.visibleFrame
        let leftWidth = (vis.width * split).rounded()
        window.setFrame(NSRect(x: vis.minX, y: vis.minY, width: leftWidth, height: vis.height), display: true, animate: true)

        // AX uses top-left origin coordinates relative to the primary screen.
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let target = CGRect(x: vis.minX + leftWidth, y: primaryHeight - vis.maxY,
                            width: vis.width - leftWidth, height: vis.height)

        let appEl = AXUIElementCreateApplication(claude.processIdentifier)
        guard let claudeWindow = mainWindow(of: appEl) else { return .noClaudeWindow }
        if (copy(claudeWindow, "AXFullScreen") as? Bool) == true {
            AXUIElementSetAttributeValue(claudeWindow, "AXFullScreen" as CFString, kCFBooleanFalse)
            try? await Task.sleep(for: .milliseconds(900))
        }
        AXUIElementSetAttributeValue(claudeWindow, kAXMinimizedAttribute as CFString, kCFBooleanFalse)

        for attempt in 0..<2 {
            let err = setFrame(claudeWindow, target)
            if err != .success { return .didNotStick("macOS refused the move (AX error \(err.rawValue)).") }
            try? await Task.sleep(for: .milliseconds(1200))
            if let now = frame(of: claudeWindow), close(now, target) {
                claude.activate()
                window.makeKeyAndOrderFront(nil)
                NSLog("[Pulsar] workspace arranged on attempt \(attempt + 1): claude=\(now)")
                return .arranged
            }
        }
        let landed = frame(of: claudeWindow).map { "\($0)" } ?? "unknown"
        return .didNotStick("asked for \(target), it is at \(landed).")
    }

    // MARK: - AX helpers

    private static func copy(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
    }

    private static func mainWindow(of app: AXUIElement) -> AXUIElement? {
        if let main = copy(app, kAXMainWindowAttribute) { return (main as! AXUIElement) }
        return (copy(app, kAXWindowsAttribute) as? [AXUIElement])?.first
    }

    private static func frame(of w: AXUIElement) -> CGRect? {
        guard let p = copy(w, kAXPositionAttribute), let s = copy(w, kAXSizeAttribute) else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    @discardableResult
    private static func setFrame(_ w: AXUIElement, _ r: CGRect) -> AXError {
        var origin = r.origin, size = r.size
        guard let sv = AXValueCreate(.cgSize, &size), let pv = AXValueCreate(.cgPoint, &origin) else { return .failure }
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
        let e = AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
        return e
    }

    private static func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 24 && abs(a.minY - b.minY) < 24
            && abs(a.width - b.width) < 40 && abs(a.height - b.height) < 40
    }
}
