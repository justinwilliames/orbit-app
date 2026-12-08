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
        _ = MissionLinks.urlAction()
    }

    func testPromptShapeForEachKindOfItem() {
        let pr = URL(string: "https://github.com/example/repo/pull/1")!
        XCTAssertEqual(MissionLinks.prompt(title: "Cart chaser", detail: "Choose a subject line", url: pr),
                       "Cart chaser: Choose a subject line. https://github.com/example/repo/pull/1")
        XCTAssertEqual(MissionLinks.prompt(title: " Cart\n chaser ", detail: "Two options are ready."), "Cart chaser: Two options are ready.")
        XCTAssertEqual(MissionLinks.prompt(title: "Cart chaser"), "Cart chaser: ")
        XCTAssertEqual(MissionLinks.prompt(title: "", url: pr), "This work: https://github.com/example/repo/pull/1")
        // App schemes and files never ride along into the draft.
        XCTAssertEqual(MissionLinks.prompt(title: "X", url: URL(string: "slack://open")!), "X: ")
        XCTAssertEqual(MissionLinks.prompt(title: "X", url: URL(string: "file:///etc/hosts")!), "X: ")
    }

    func testEveryMissionsClickGoesThroughTheDrafterNeverThePresenter() {
        let oldDrafter = MissionLinks.drafter, oldPresenter = MissionLinks.presenter
        defer { MissionLinks.drafter = oldDrafter; MissionLinks.presenter = oldPresenter }
        var drafts: [String] = [], presented: [MissionLinks.Destination] = []
        MissionLinks.drafter = { text, _ in drafts.append(text) }
        MissionLinks.presenter = { destination, _ in presented.append(destination) }
        let artifact = URL(string: "https://claude.ai/public/artifacts/0000")!
        MissionLinks.ask(title: "Report", detail: "Preview", url: artifact)
        XCTAssertEqual(drafts, ["Report: Preview. https://claude.ai/public/artifacts/0000"])
        XCTAssertEqual(presented, [], "Missions clicks never open the in-app browser, Slack pane or any app")
    }

    /// Missions sources call `MissionLinks.ask` (or the WorkLogView `draft` hook), never `MissionLinks.open`,
    /// `SessionLink.open*` or the in-app browser.
    func testMissionsSourcesNeverOpenAPage() throws {
        let openers = [#"\bMissionLinks\.open\s*\("#, #"\bInAppBrowser\b"#, #"\bSessionLink\.open"#, #"\bSlackWebModel\b"#]
        var failures: [String] = []
        for name in Self.missionFiles where name != "MissionLinks.swift" {
            let code = Self.code(try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8))
            for pattern in openers where code.range(of: pattern, options: .regularExpression) != nil { failures.append("\(name) matches \(pattern)") }
        }
        XCTAssertEqual(failures, [])
        let view = Self.code(try String(contentsOf: sources.appendingPathComponent("WorkLogView.swift"), encoding: .utf8))
        XCTAssertTrue(view.contains("MissionLinks.drafter("), "WorkLogView's default draft goes through MissionLinks.drafter")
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
