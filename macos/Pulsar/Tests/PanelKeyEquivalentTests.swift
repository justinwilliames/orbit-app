import XCTest
import SwiftUI
import WebKit
@testable import Pulsar

/// Key equivalents reach the page in a web panel first; Pulsar's own chords fire only when the page leaves them.
@MainActor
final class PanelKeyEquivalentTests: XCTestCase {
    private func keyEvent(_ chars: String, _ flags: NSEvent.ModifierFlags, window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: chars,
                         charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 0)!
    }

    final class Fired { var one = 0 }

    func testUnownedKeyEquivalentsReachThePage() async throws {
        guard ProcessInfo.processInfo.environment["PULSAR_WEBKIT_TESTS"] == "1" else {
            throw XCTSkip("Opt in with PULSAR_WEBKIT_TESTS=1 outside the restricted build sandbox; WebKit helper processes need macOS service access.")
        }
        let fired = Fired()
        let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
        let web = PanelWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: config)
        let root = ZStack {
            Group {
                Button("One") { fired.one += 1 }.keyboardShortcut("1", modifiers: .command)
                Button("Slack") {}.keyboardShortcut("\\", modifiers: .command)
                Button("Reload") {}.keyboardShortcut("r", modifiers: .command)
            }.hidden()
            SlackWebView(webView: web)
        }
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: root)
        window.makeKeyAndOrderFront(nil)
        web.loadHTMLString("""
        <textarea id=t autofocus></textarea><script>
        window.keys=[]; document.addEventListener('keydown', e => { window.keys.push((e.metaKey?'M':'')+(e.shiftKey?'S':'')+e.key.toLowerCase()); if (e.key !== '1') e.preventDefault(); }, true);
        </script>
        """, baseURL: URL(string: "https://app.slack.com/"))
        defer { window.orderOut(nil) }
        var ready = false
        for _ in 0..<50 {
            if (try? await web.evaluateJavaScript("!!document.getElementById('t')")) as? Bool == true { ready = true; break }
            try await SafeSleep.sleep( .milliseconds(100))
        }
        XCTAssertTrue(ready, "The keyboard fixture must be loaded before sending events")
        window.makeFirstResponder(web)
        _ = try await web.evaluateJavaScript("document.getElementById('t').focus(); true")
        for (c, f) in [("d", NSEvent.ModifierFlags([.command, .shift])), ("k", [.command]), ("[", [.command]), ("]", [.command]), ("k", [.command, .shift]), ("1", [.command])] {
            NSApp.sendEvent(keyEvent(c, f, window: window))
        }
        try await SafeSleep.sleep( .milliseconds(500))
        let keys = try await web.evaluateJavaScript("window.keys.join(',')") as? String
        print("PANELKEYS:", keys ?? "nil")
        // The page sees every chord first, Pulsar's own included; a chord the page leaves
        // alone (⌘1 here) then falls through to Pulsar's shortcut.
        XCTAssertEqual(keys, "MSd,Mk,M[,M],MSk,M1")
        XCTAssertEqual(fired.one, 1)
        window.orderOut(nil)
    }
}
