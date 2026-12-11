import Foundation
import XCTest
@testable import Pulsar

/// Security review, 11 Dec 2026: token comparison, private log modes and log rotation.
final class SecurityHardeningTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hardening-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testConstantTimeEqualsMatchesOnlyTheSameToken() {
        XCTAssertTrue(DaemonAuth.constantTimeEquals("abc123", "abc123"))
        XCTAssertFalse(DaemonAuth.constantTimeEquals("abc123", "abc124"))
        XCTAssertFalse(DaemonAuth.constantTimeEquals("abc123", "abc12"))
        XCTAssertFalse(DaemonAuth.constantTimeEquals("", "abc123"))
        XCTAssertFalse(DaemonAuth.constantTimeEquals("abc123x", "abc123"))
        XCTAssertTrue(DaemonAuth.constantTimeEquals("", ""))
    }

    func testPrivateLogTightensAnExisting0644File() throws {
        let file = try folder().appendingPathComponent("permission-feed.jsonl")
        try Data("old\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        try PrivateLog.append(Data("new\n".utf8), to: file)
        XCTAssertEqual(try mode(file), 0o600)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "old\nnew\n")
    }

    func testPrivateLogRotatesBySizeAndKeepsTwoOldFiles() throws {
        let file = try folder().appendingPathComponent("pulsar-events.jsonl")
        let line = Data(String(repeating: "x", count: 99).utf8) + Data([10])
        for _ in 0..<10 { try PrivateLog.append(line, to: file, maxBytes: 300, keep: 2) }
        let one = PrivateLog.generation(file, 1), two = PrivateLog.generation(file, 2), three = PrivateLog.generation(file, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: one.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: two.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: three.path))
        for url in [file, one, two] {
            let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber).intValue
            XCTAssertLessThanOrEqual(size, 300, url.lastPathComponent)
            XCTAssertEqual(try mode(url), 0o600, url.lastPathComponent)
        }
        // 10 lines of 100 bytes, 3 per file: 1 in the live file, 3 in .1, 3 in .2, 3 dropped.
        XCTAssertEqual(try Data(contentsOf: file).count, 100)
    }

    func testOrchestratorFeedWritesA0600File() throws {
        let home = try folder()
        OrchestratorFeed.append(["kind": "test"], to: "health-alerts.jsonl", home: home)
        let file = home.appendingPathComponent(".claude/pulsar/health-alerts.jsonl")
        XCTAssertEqual(try mode(file), 0o600)
        XCTAssertEqual(try mode(file.deletingLastPathComponent()), 0o700)
    }
}
