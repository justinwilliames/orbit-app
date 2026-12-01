import XCTest
import AppKit
import SwiftUI
import QuartzCore
import WebKit
@testable import Pulsar

@MainActor
final class PreloadTests: XCTestCase {
    final class Counts: NSObject, WKNavigationDelegate {
        var observedTabs = Set<CommandCentreView.Tab>()
        var loadPages = false
        var creations = 0
        var navigations = 0
        var finished = 0
        var mounted = Set<String>()
        var unmounted = Set<String>()
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { navigations += 1 }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished += 1 }
    }

    struct CountedWebPane: NSViewRepresentable {
        let counts: Counts
        let name: String
        var tab: CommandCentreView.Tab = .chief
        func makeNSView(context: Context) -> WKWebView {
            counts.creations += 1
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.preferences.inactiveSchedulingPolicy = .none
            let view = PanelWebView(frame: .zero, configuration: config)
            view.navigationDelegate = counts
            if counts.loadPages {
                view.loadHTMLString("<html><body><input value='retained'><p>\(name)</p></body></html>", baseURL: nil)
            }
            return view
        }
        func updateNSView(_ view: WKWebView, context: Context) { counts.observedTabs.insert(tab) }
    }

    final class Selection: ObservableObject {
        @Published var slack = true
    }
    struct Harness: View {
        @ObservedObject var selection: CommandCentreSelection
        @ObservedObject var slack: Selection
        let counts: Counts
        var body: some View {
            HStack {
                RetainedTabStack(selection: selection.tab,
                    orchestrator: CountedWebPane(counts: counts, name: "Orchestrator", tab: selection.tab),
                    missions: nativePane("Missions"), centre: nativePane("Command Centre"))
                CountedWebPane(counts: counts, name: "Slack")
                    .opacity(slack.slack ? 1 : 0).allowsHitTesting(slack.slack)
            }
        }
        func nativePane(_ name: String) -> some View {
            Text(name).onAppear { counts.mounted.insert(name) }
                .onDisappear { counts.unmounted.insert(name) }
        }
    }

    func testSixtySwitchesRetainWindowAttachedWebViewsAndNativePanes() async throws {
        try await exerciseRetainedPanes(loadPages: false)
    }

    func testOfflinePagesPreloadAndDraftsSurviveSixtySwitches() async throws {
        guard ProcessInfo.processInfo.environment["PULSAR_WEBKIT_TESTS"] == "1" else {
            throw XCTSkip("PULSAR_WEBKIT_TESTS=1 requires macOS WebKit helper service access outside the restricted build sandbox.")
        }
        try await exerciseRetainedPanes(loadPages: true)
    }

    private func exerciseRetainedPanes(loadPages: Bool) async throws {
        _ = NSApplication.shared
        let selection = CommandCentreSelection(tab: .chief)
        let slack = Selection()
        let counts = Counts()
        counts.loadPages = loadPages
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Harness(selection: selection, slack: slack, counts: counts))
        window.contentView?.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil); window.contentView = nil }
        for _ in 0..<100 {
            if (!loadPages || counts.finished == 2) && counts.mounted.count == 2 { break }
            try await SafeSleep.sleep( .milliseconds(50))
        }
        XCTAssertFalse(window.isVisible, "Preloading must not order the window front")
        XCTAssertEqual(counts.creations, 2)
        if loadPages { XCTAssertEqual(counts.finished, 2, "Both offline web pages load before the window opens") }
        XCTAssertEqual(counts.mounted, ["Missions", "Command Centre"])
        let initialNavigations = counts.navigations
        let views = descendants(window.contentView!).compactMap { $0 as? WKWebView }
        XCTAssertEqual(views.count, 2)
        XCTAssertTrue(views.allSatisfy { $0.window === window })
        for view in views where loadPages {
            _ = try await view.evaluateJavaScript("document.querySelector('input').value = 'draft survives'; true")
        }
        // Exercise real SwiftUI updates, not just a selection model or a visibility flag.
        window.orderFrontRegardless()
        for index in 0..<60 {
            selection.tab = CommandCentreView.Tab.allCases[index % 3]
            slack.slack = index % 2 == 0
            try await SafeSleep.sleep( .milliseconds(20))
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            // XCTest does not run NSApplication's normal layer display loop.
            for probe in descendants(window.contentView!).compactMap({ $0 as? TabFrameProbe.Probe }) {
                probe.layer?.displayIfNeeded()
            }
            CATransaction.flush()
        }
        window.orderOut(nil)
        window.orderFrontRegardless()
        try await SafeSleep.sleep( .milliseconds(100))
        XCTAssertEqual(counts.observedTabs, Set(CommandCentreView.Tab.allCases), "The harness must render every selection")
        XCTAssertEqual(counts.creations, 2)
        XCTAssertEqual(counts.navigations, initialNavigations, "Tab switches and reopen never navigate")
        XCTAssertTrue(counts.unmounted.isEmpty, "Native panes retain their cached state too")
        let after = descendants(window.contentView!).compactMap { $0 as? WKWebView }
        XCTAssertEqual(Set(after.map(ObjectIdentifier.init)), Set(views.map(ObjectIdentifier.init)))
        for view in after {
            XCTAssertTrue(view.window === window)
            XCTAssertEqual(view.configuration.preferences.inactiveSchedulingPolicy, .none)
            if loadPages {
                let draft = try await view.evaluateJavaScript("document.querySelector('input').value") as? String
                XCTAssertEqual(draft, "draft survives")
            }
        }
        print("PRELOAD: 60 tab switches + Slack toggles + reopen; creations=\(counts.creations); navigation delta=\(counts.navigations - initialNavigations)")
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    func testNoRetiredUserFacingNamesInSourceLiteralsOrREADME() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sources = repo.appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
        let literals = try NSRegularExpression(pattern: #""(?:\\.|[^"\\])*""#)
        let retired = try NSRegularExpression(pattern: #"\b(?:Workload|Projects)\b"#)
        for case let file as URL in files where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8) as NSString
            for match in literals.matches(in: source as String, range: NSRange(location: 0, length: source.length)) {
                let literal = source.substring(with: match.range)
                XCTAssertNil(retired.firstMatch(in: literal, range: NSRange(literal.startIndex..., in: literal)), "\(file.lastPathComponent): \(literal)")
            }
        }
        let readme = try String(contentsOf: repo.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("README.md"), encoding: .utf8)
        XCTAssertNil(retired.firstMatch(in: readme, range: NSRange(readme.startIndex..., in: readme)))
        XCTAssertEqual(CommandCentreView.Tab.programs.rawValue, "Missions")
    }

    func testExistingStoredKeysRemainReadable() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try Data(#"{"chiefOfStaffSessionId":"chief","commandCentreSessionId":"centre","sections":{"work":["mission"]}}"#.utf8)
            .write(to: home.appendingPathComponent(".claude/command-centre.json"))
        XCTAssertEqual(SetupStatus.seatIDs(home: home), ["chiefOfStaffSessionId": "chief", "commandCentreSessionId": "centre"])
        let config = CommandCentreConfig.load(from: home.appendingPathComponent(".claude/command-centre.json")).0
        XCTAssertEqual(config.chiefOfStaffSessionId, "chief")
        XCTAssertEqual(config.commandCentreSessionId, "centre")
    }
}

final class SafeSleepLintTests: XCTestCase {
    /// `Task.sleep(for:)` crashed the app twice on 1 Dec 2026; every sleep goes through SafeSleep.
    func testNoDurationTaskSleepInSources() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" && $0.lastPathComponent != "SafeSleep.swift" }
        for file in files {
            let code = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            XCTAssertFalse(code.contains("Task.sleep(for:"), file.lastPathComponent)
            XCTAssertFalse(code.contains(".sleep(for:"), file.lastPathComponent)
        }
    }

    func testSafeSleepWaitsRoughlyTheDuration() async throws {
        let start = Date()
        try await SafeSleep.sleep(.milliseconds(120))
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 0.1)
    }
}
