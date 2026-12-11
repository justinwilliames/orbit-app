import XCTest
@testable import Pulsar

/// Lean defaults for new installs: daily seat rotation is off with no stored preference
/// (security review, 11 Dec 2026; it was on from 10 Dec), and Setup warns about MEMORY.md
/// files Claude Code only partly loads.
@MainActor
final class LeanSetupTests: XCTestCase {
    // MARK: Seat rotation default

    func testFreshInstallLoadsRotationOffWithoutWritingAnything() {
        let name = "PulsarTests.leanSetup." + UUID().uuidString, defaults = TestDefaults.suite(name)!
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertNil(defaults.object(forKey: SeatRotationSettings.enabledKey))
        let service = SeatRotationService(defaults: defaults)
        XCTAssertFalse(service.settings.enabled)
        // Reading the settings must not store a value: the default stays the code default.
        XCTAssertNil(defaults.object(forKey: SeatRotationSettings.enabledKey))
        XCTAssertFalse(SeatRotationClock.isDue(now: Date(timeIntervalSince1970: 1_765_389_600), // 2025-12-10T18:00Z, 04:00 Brisbane
                                              seatCreatedAt: Date(timeIntervalSince1970: 0),
                                              lastAttemptAt: nil, settings: service.settings))
    }

    func testChangingAnotherRotationSettingKeepsRotationOff() {
        let name = "PulsarTests.leanSetup." + UUID().uuidString, defaults = TestDefaults.suite(name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let service = SeatRotationService(defaults: defaults)
        var s = service.settings; s.hour = 6; service.settings = s
        XCTAssertEqual(defaults.object(forKey: SeatRotationSettings.enabledKey) as? Bool, false)
        XCTAssertFalse(SeatRotationSettings.load(defaults).enabled)
    }

    func testOnlyTheSettingsTypeWritesTheRotationSwitch() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
        let files = (FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
        XCTAssertGreaterThan(files.count, 100)
        for file in files where file.pathExtension == "swift" && file.lastPathComponent != "SeatRotation.swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("seatRotation.enabled"), file.lastPathComponent)
            XCTAssertFalse(text.contains("SeatRotationSettings.enabledKey"), file.lastPathComponent)
        }
    }

    // MARK: Memory hygiene

    private func tempHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lean-setup-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func writeMemory(_ home: URL, project: String?, lines: Int, width: Int = 10) throws -> URL {
        let dir = project.map { home.appendingPathComponent(".claude/projects/\($0)/memory") }
            ?? home.appendingPathComponent(".claude/memory")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("MEMORY.md")
        let line = String(repeating: "x", count: width) + "\n"
        try Data(String(repeating: line, count: lines).utf8).write(to: url)
        return url
    }

    func testLineCountMatchesHowAFileReads() {
        XCTAssertEqual(MemoryHygiene.lineCount(Data()), 0)
        XCTAssertEqual(MemoryHygiene.lineCount(Data("a".utf8)), 1)
        XCTAssertEqual(MemoryHygiene.lineCount(Data("a\n".utf8)), 1)
        XCTAssertEqual(MemoryHygiene.lineCount(Data("a\nb".utf8)), 2)
        XCTAssertEqual(MemoryHygiene.lineCount(Data("a\n\n".utf8)), 2)
    }

    func testFlagsOnlyFilesOverALimitAndNeverChangesThem() throws {
        let home = try tempHome()
        _ = try writeMemory(home, project: "-small", lines: 10)
        _ = try writeMemory(home, project: "-at-limit", lines: 200)
        let long = try writeMemory(home, project: "-long", lines: 250)
        let wide = try writeMemory(home, project: "-wide", lines: 100, width: 300)   // about 30KB
        let global = try writeMemory(home, project: nil, lines: 201)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude/projects/-no-memory"),
                                                withIntermediateDirectories: true)
        let before = try [long, wide, global].map { try Data(contentsOf: $0) }

        let found = MemoryHygiene.oversized(home: home)
        XCTAssertEqual(found.map { $0.url.standardizedFileURL.path },
                       [long, global, wide].map { $0.standardizedFileURL.path })
        XCTAssertEqual(found.map(\.lines), [250, 201, 100])
        XCTAssertEqual(found.last?.bytes, 30_100)
        XCTAssertEqual(try [long, wide, global].map { try Data(contentsOf: $0) }, before)

        XCTAssertEqual(found[0].message(home: home),
                       "~/.claude/projects/-long/memory/MEMORY.md is 250 lines. Claude Code only loads the first 200 lines or 25KB of it. Shorten it so nothing is left out.")
        XCTAssertTrue(found[2].message(home: home).hasPrefix("~/.claude/projects/-wide/memory/MEMORY.md is 30KB."))
    }

    func testNoClaudeFolderMeansNoWarnings() throws {
        XCTAssertEqual(MemoryHygiene.oversized(home: try tempHome()), [])
    }
}
