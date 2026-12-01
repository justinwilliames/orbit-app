import XCTest
@testable import Pulsar

final class FrameSourcePolicyTests: XCTestCase {
    private let artifactPage = URL(string: "https://claude.ai/artifact/EXAMPLE")!

    func testArtifactPageAllowsOnlyTheFrameHostItNames() {
        var policy = FrameSourcePolicy()
        policy.add(cspHeader: "default-src 'self'; frame-src https://abc-123.frame.claudeusercontent.com; script-src 'self'",
                   documentURL: artifactPage)
        XCTAssertTrue(policy.allows(URL(string: "https://abc-123.frame.claudeusercontent.com/x")!))
        XCTAssertFalse(policy.allows(URL(string: "https://other.frame.claudeusercontent.com/")!))
        XCTAssertFalse(policy.allows(URL(string: "http://abc-123.frame.claudeusercontent.com/")!))
    }

    func testWildcardsBareHostsSelfAndKeywords() {
        let sources = FrameSourcePolicy.sources(
            fromCSP: "frame-src 'self' a.example.com *.hcaptcha.com https://www.example.org:443/path 'none' 'nonce-x'",
            documentURL: artifactPage)
        XCTAssertEqual(sources, ["https://claude.ai", "a.example.com", "*.hcaptcha.com", "https://www.example.org:443/path"])
        var policy = FrameSourcePolicy(); policy.add(cspHeader: "frame-src " + sources.joined(separator: " "), documentURL: artifactPage)
        for ok in ["https://claude.ai/", "https://a.example.com/", "https://x.hcaptcha.com/", "https://www.example.org/"] {
            XCTAssertTrue(policy.allows(URL(string: ok)!), ok)
        }
        for no in ["https://hcaptcha.com.evil.test/", "https://b.example.com/", "https://evilclaude.ai/"] {
            XCTAssertFalse(policy.allows(URL(string: no)!), no)
        }
    }

    func testFallsBackToChildSrcThenDefaultSrcAndNeverToNothing() {
        XCTAssertEqual(FrameSourcePolicy.sources(fromCSP: "child-src c.test; default-src d.test", documentURL: artifactPage), ["c.test"])
        XCTAssertEqual(FrameSourcePolicy.sources(fromCSP: "default-src d.test", documentURL: artifactPage), ["d.test"])
        XCTAssertEqual(FrameSourcePolicy.sources(fromCSP: "script-src 'self'", documentURL: artifactPage), [])
        XCTAssertFalse(FrameSourcePolicy().allows(URL(string: "https://claude.ai/")!))
    }
}
