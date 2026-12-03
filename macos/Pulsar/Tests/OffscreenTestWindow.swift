import AppKit
import XCTest

/// Every window a test creates. It lives far off every display, is fully transparent and
/// ignores the mouse, and refuses AppKit's usual move back onto a screen, so a test run never
/// shows anything over the user's work (1 Dec 2026: a Missions test window appeared on the
/// owner's screen). A lint test rejects plain NSWindow/NSPanel construction in Tests.
final class OffscreenTestWindow: NSWindow {
    static let origin = NSPoint(x: -40_000, y: -40_000)

    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask,
                  backing backingStoreType: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: NSRect(origin: Self.origin, size: contentRect.size),
                   styleMask: style, backing: backingStoreType, defer: flag)
        alphaValue = 0
        ignoresMouseEvents = true
        hasShadow = false
        isReleasedWhenClosed = false
        collectionBehavior = [.transient, .ignoresCycle]
    }

    /// Pixel measurements must not depend on which display is attached.
    var pinnedBackingScale: CGFloat?
    override var backingScaleFactor: CGFloat { pinnedBackingScale ?? super.backingScaleFactor }

    /// Exercise visible/occluded scheduling without ever putting pixels on a display.
    var simulatedOcclusion: NSWindow.OcclusionState?
    var simulatedMiniaturized: Bool?
    override var isMiniaturized: Bool { simulatedMiniaturized ?? super.isMiniaturized }
    override var occlusionState: NSWindow.OcclusionState { simulatedOcclusion ?? super.occlusionState }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        NSRect(origin: Self.origin, size: frameRect.size)
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        super.setFrame(NSRect(origin: Self.origin, size: frameRect.size), display: flag)
    }

    override func setFrameOrigin(_ point: NSPoint) { super.setFrameOrigin(Self.origin) }

    /// True if any part of the window could be seen on a connected display.
    var isOnAnyScreen: Bool {
        alphaValue > 0 && NSScreen.screens.contains { $0.frame.intersects(frame) }
    }
}

final class TestWindowsStayOffscreenTests: XCTestCase {
    func testNoTestCreatesAVisibleWindow() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(at: tests, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "OffscreenTestWindow.swift" }
        for file in files {
            let code = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(code.contains("NSWindow(contentRect"), "\(file.lastPathComponent): use OffscreenTestWindow")
            XCTAssertFalse(code.contains("NSPanel("), "\(file.lastPathComponent): use OffscreenTestWindow")
        }
    }

    @MainActor
    func testOffscreenWindowNeverLandsOnAScreen() {
        _ = NSApplication.shared
        let window = OffscreenTestWindow(contentRect: NSRect(x: 100, y: 100, width: 800, height: 600),
                                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.makeKeyAndOrderFront(nil)
        window.setFrame(NSRect(x: 0, y: 0, width: 900, height: 700), display: true)
        window.center()
        XCTAssertFalse(window.isOnAnyScreen)
        window.orderOut(nil)
    }
}
