import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import Pulsar

/// Justin, 8 Dec 2026: "missions should never link out of the app".
@MainActor
final class MissionLinksTests: XCTestCase {
    private var sources: URL {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent(); url.deleteLastPathComponent()
        return url.appendingPathComponent("Sources/CommandCentre")
    }

    /// Every file that draws or routes a Missions link. A new one belongs here.
    static let missionFiles = ["WorkLogView.swift", "WorkLog.swift", "MissionsView.swift", "Missions.swift",
                               "AnswerInboxView.swift", "AnswerInbox.swift", "UserWaits.swift", "WorkloadBoard.swift",
                               "MissionLinks.swift"]

    /// Calls that hand a URL to the system (default browser, Slack app, Claude app) or to SwiftUI's
    /// default `openURL`, which does the same.
    static let systemOpeners = [
        #"\bNSWorkspace\b"#, #"@Environment\s*\(\s*\\\.openURL\s*\)"#, #"\bopenURL\s*\("#,
        #"(?<![A-Za-z])Link\s*\("#, #"\bEventLink\s*\("#, #"\bopenInClaudeApp\b"#, #"\bLSOpen"#,
    ]

    static func code(_ source: String) -> String {
        let ignored = "(?s)/\\*.*?\\*/|//[^\\n]*|#*\"\"\".*?\"\"\"#*|#*\"(?:\\\\.|[^\"\\\\])*\"#*"
        let regex = try! NSRegularExpression(pattern: ignored)
        return regex.stringByReplacingMatches(in: source, range: NSRange(source.startIndex..., in: source), withTemplate: " ")
    }

    func testNoMissionsFileOpensALinkInTheSystem() throws {
        var failures: [String] = []
        for name in Self.missionFiles {
            let code = Self.code(try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8))
            for pattern in Self.systemOpeners where code.range(of: pattern, options: .regularExpression) != nil {
                failures.append("\(name) matches \(pattern)")
            }
        }
        XCTAssertEqual(failures, [], "Missions links must open inside the app through MissionLinks, never in the system")
    }

    func testTheGuardCatchesASystemOpen() {
        for line in ["NSWorkspace.shared.open(link)", "if let link = row.link { openURL(link) }",
                     "@Environment(\\.openURL) private var openURL", "Link(\"Open\", destination: url)",
                     "EventLink(id: \"x\", surface: \"y\", \"Open\", destination: url)", "SessionLink.openInClaudeApp(id)"] {
            XCTAssertTrue(Self.systemOpeners.contains { Self.code(line).range(of: $0, options: .regularExpression) != nil }, line)
        }
        XCTAssertFalse(Self.systemOpeners.contains { Self.code("// NSWorkspace.shared.open(url)\nMissionLinks.open(url)").range(of: $0, options: .regularExpression) != nil })
    }

    func testEachLinkKindHasAnInAppHome() {
        let slack = URL(string: "https://example-team.slack.com/archives/C000/p1700000000000100?thread_ts=1700000000.000100")!
        XCTAssertEqual(MissionLinks.destination(slack), .slack(slack))
        let artifact = URL(string: "https://claude.ai/public/artifacts/0000")!
        XCTAssertEqual(MissionLinks.destination(artifact), .claude(artifact))
        let session = URL(string: "https://claude.ai/code/session_abc")!
        XCTAssertEqual(MissionLinks.destination(session), .claude(session))
        for raw in ["https://github.com/example/repo/pull/1", "https://www.notion.so/page", "https://dashboard.braze.com/x", "http://example.com"] {
            let url = URL(string: raw)!
            XCTAssertEqual(MissionLinks.destination(url), .browser(url), raw)
        }
        for raw in ["slack://channel?id=C1", "claude://claude.ai/epitaxy/x", "mailto:a@example.com", "file:///etc/hosts",
                    "https://user:pass@example.com", "javascript:alert(1)", "http://slack.com.example.com.evil/x"] {
            let url = URL(string: raw)!
            if raw.hasPrefix("http://slack") { XCTAssertEqual(MissionLinks.destination(url), .browser(url)); continue }
            XCTAssertNil(MissionLinks.destination(url), raw)
        }
    }

    func testOpenRoutesThroughThePresenterOnly() {
        let original = MissionLinks.presenter
        defer { MissionLinks.presenter = original }
        var seen: [MissionLinks.Destination] = []
        MissionLinks.presenter = { destination, _ in seen.append(destination) }
        MissionLinks.open(URL(string: "https://github.com/example/repo/pull/1")!)
        MissionLinks.open(URL(string: "slack://open")!)
        XCTAssertEqual(seen, [.browser(URL(string: "https://github.com/example/repo/pull/1")!)])
        _ = MissionLinks.urlAction
    }

    func testTheInAppBrowserKeepsPagesInItsOwnWindow() {
        XCTAssertEqual(InAppBrowser.decide(URL(string: "https://github.com/x"), opensNewWindow: false), .allow)
        XCTAssertEqual(InAppBrowser.decide(URL(string: "https://github.com/x"), opensNewWindow: true), .loadHere)
        for raw in ["slack://open", "claude://x", "mailto:a@example.com", "file:///tmp/x", "itms-apps://x", "zoommtg://x"] {
            XCTAssertEqual(InAppBrowser.decide(URL(string: raw), opensNewWindow: false), .cancel, raw)
            XCTAssertEqual(InAppBrowser.decide(URL(string: raw), opensNewWindow: true), .cancel, raw)
        }
        XCTAssertEqual(InAppBrowser.decide(nil, opensNewWindow: false), .cancel)
    }
}
