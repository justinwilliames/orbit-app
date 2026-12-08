import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor
final class SupportDevelopmentTests: XCTestCase {
    private func height(_ view: some View) -> CGFloat {
        let host = NSHostingView(rootView: VStack(spacing: 0) { view }.frame(width: 420))
        return host.fittingSize.height
    }

    func testShippedDefaultIsEmptySoItemIsHidden() {
        XCTAssertEqual(SupportDevelopment.supportURL, "")
        XCTAssertNil(SupportDevelopment.url(SupportDevelopment.supportURL))
    }

    func testUrlValidation() {
        XCTAssertNil(SupportDevelopment.url("   "))
        XCTAssertNil(SupportDevelopment.url("http://donate.stripe.com/x"))
        XCTAssertNil(SupportDevelopment.url("javascript:alert(1)"))
        XCTAssertEqual(SupportDevelopment.url(" https://donate.stripe.com/abc ")?.absoluteString, "https://donate.stripe.com/abc")
    }

    func testRendersWhenSetAndHiddenWhenEmpty() {
        let set = SupportDevelopmentSection(supportURL: "https://donate.stripe.com/abc")
        let empty = SupportDevelopmentSection(supportURL: "")
        XCTAssertTrue(set.isVisible)
        XCTAssertFalse(empty.isVisible)
        XCTAssertGreaterThan(height(set), 20)
        XCTAssertLessThan(height(empty), 1)
        XCTAssertGreaterThan(height(SupportDevelopmentSection(placement: .about, supportURL: "https://donate.stripe.com/abc")), 20)
        XCTAssertLessThan(height(SupportDevelopmentSection(placement: .about, supportURL: "")), 1)
    }

    func testButtonRoutesThroughTheInAppOpener() {
        let oldOpener = SupportDevelopment.opener, oldPresenter = MissionLinks.presenter
        defer { SupportDevelopment.opener = oldOpener; MissionLinks.presenter = oldPresenter }
        var presented: [MissionLinks.Destination] = []
        MissionLinks.presenter = { destination, _ in presented.append(destination) }
        // The default opener is MissionLinks.open: it reaches the in-app browser, never the system.
        SupportDevelopment.opener = oldOpener
        let url = URL(string: "https://donate.stripe.com/abc")!
        SupportDevelopment.open(url)
        XCTAssertEqual(presented, [.browser(url)])
    }

    func testSectionActionCallsOpenWithTheConfiguredUrl() {
        var opened: [URL] = []
        let section = SupportDevelopmentSection(supportURL: "https://donate.stripe.com/abc") { opened.append($0) }
        section.open(SupportDevelopment.url(section.supportURL)!)
        XCTAssertEqual(opened.map(\.absoluteString), ["https://donate.stripe.com/abc"])
    }

    func testNoPaymentCodeOrSystemOpenerInTheFile() throws {
        var url = URL(fileURLWithPath: #filePath); url.deleteLastPathComponent(); url.deleteLastPathComponent()
        let code = MissionLinksTests.code(try String(contentsOf: url.appendingPathComponent("Sources/Views/Popover/SupportDevelopment.swift"), encoding: .utf8))
        for pattern in MissionLinksTests.systemOpeners + [#"\bStripe"#, #"\bStoreKit\b"#, #"\bPassKit\b"#] {
            XCTAssertNil(code.range(of: pattern, options: .regularExpression), pattern)
        }
    }

    /// The About screen links only to GitHub. The old yourorbit.team site is retired.
    func testAboutScreenHasNoRetiredSiteLink() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Views/Popover/AboutView.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        XCTAssertFalse(text.contains("yourorbit.team"))
        XCTAssertTrue(text.contains(#"EventLink(id: "AboutView.link2", surface: "AboutView", "Report an issue", destination: issuesURL)"#))
        XCTAssertTrue(text.contains(#""https://github.com/justinwilliames/pulsar-by-orbit/issues""#))
    }
}
